"""Local Markdown storage for subjective health memory."""
from __future__ import annotations

from contextlib import ExitStack, contextmanager, nullcontext
import ctypes
from dataclasses import dataclass, field, replace
from datetime import date, datetime, timedelta
import errno
import fcntl
from hashlib import sha256
from io import StringIO
import json
import os
from pathlib import Path
import re
import stat
import sys
from uuid import UUID, uuid4


DEFAULT_MEMORY_ROOT = Path("~/Library/Application Support/OpenHealthAgent/memory")
SCHEMA_VERSION = "oha-memory-md-v1"
SECTIONS = {
    "profile": {
        "goals": "## 目标（Goals）",
        "lifestyle": "## 运动与作息画像（Lifestyle & Baseline）",
        "preferences": "## 沟通与教练偏好（Preferences）",
        "health_context": "## 生理情境与非临床背景（Health Context）",
        "guardrails": "## 长期约束与防线（Guardrails）",
    },
    "active_context": {
        "events": "## 近期日程与环境变化（Events）",
        "mood": "## 近期主观体感与压力（Mood & Energy）",
        "proposed": "## 待确认记忆提议（Proposed Updates）",
    },
}
BUDGETS = {"profile": 16384, "active_context": 12288}
TITLES = {"profile": "# 长期健康背景画像", "active_context": "# 短期活跃上下文"}
CHANGELOG = "changelog.md"
CHANGELOG_HEADER = "# 记忆变更流水（只追加）\n"
MEMORY_SPEC = """\
# OpenHealthAgent 本机健康记忆规范（oha-memory-md-v1）

每位成员在独立目录保存个人主观记忆。profile.md 保存长期画像，
active_context.md 保存短期体感、事件和待确认提议。changelog.md 记录变更，
archive/YYYY-MM.md 保存归档。简报只读取长期画像和未过期活跃上下文。

通过 MCP / CLI 读取并取得 etag，再按条目 ID 增量写入。遇 409 时重新读取并合并。
直接编辑时保留 YAML 头（含 member_id）、条目 ID、手写段落和换行，并使用原子替换。
profile.md 硬上限 16 KiB，active_context.md 硬上限 12 KiB。

短期条目须写具体过期日，写入后在对话中告知。机主明确要求长期记住时可直接更新
profile.md。Agent 自行归纳的长期规律先写入待确认分区，默认 14 天后过期。

生理数值从健康仓库实时查询。请勿记入生理流水、无影响的闲聊、临床诊断、
疾病推断、用药处方或其他成员的隐私。
"""

_SLUG = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,30}[a-z0-9])?")
_ENTRY_ID = r"mem_[0-9]{8}_[0-9]{2,}"
_ENTRY_PREFIX = re.compile(r"^-\s+\x60\[(?P<entry_id>" + _ENTRY_ID + r")\]\x60\s+")
_ENTRY_BODY = re.compile(
    r"\*\*(?P<fact>.+?)\*\*\s+\|\s+生效:\s*(?P<valid_from>\S+)\s+"
    r"\|\s+过期:\s*(?P<expires_at>\S+)\s+\|\s+状态:\s*(?P<status>confirmed|proposed)\s+"
    r"\|\s+来源:\s*(?P<source>\S+)[ \t]*"
)
_SOURCE = re.compile(r"(?:agent:[a-zA-Z0-9_-]+|mac-ui|manual-edit)")
_DATE = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
_ARCHIVE = re.compile(r"[0-9]{4}-(?:0[1-9]|1[0-2])\.md")
_FENCE = re.compile(r"^ {0,3}(\x60{3,}|~{3,})(.*)$")
_HEADING = re.compile(r"^ {0,3}#{1,2}(?:[ \t]+|$)")
_LINE_BREAK = re.compile(r"[\n\r\v\f\x1c-\x1e\x85\u2028\u2029]")
_DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


class MemoryError(Exception):
    """Base error for the Markdown memory API."""


class MemoryValidationError(MemoryError):
    def __init__(self, message: str, *, code: str = "invalid_memory_input"):
        self.code = code
        super().__init__(message)


class MemoryNotFoundError(MemoryError):
    pass


class MemoryConflictError(MemoryError):
    def __init__(self, *, current_etag: str):
        self.current_etag = current_etag
        super().__init__("memory changed on disk")


class MemoryBudgetExceededError(MemoryError):
    def __init__(self, doc_type: str, byte_size: int):
        self.doc_type = doc_type
        self.byte_size = byte_size
        self.limit = BUDGETS[doc_type]
        super().__init__(f"{doc_type}.md exceeds the {self.limit} byte budget")


class MemoryFormatError(MemoryError):
    pass


class MemoryPathError(MemoryError):
    pass


class _DiskChanged(OSError):
    """An editor changed a publication target after it was read."""


def _etag(profile: bytes | None, active: bytes | None) -> str:
    return sha256((profile or b"") + b"\0" + (active or b"")).hexdigest()


def _local_date(value, name: str, *, default: date | None = None) -> date | None:
    if value is None:
        return default
    if type(value) is date:
        return value
    if isinstance(value, str) and _DATE.fullmatch(value):
        try:
            return date.fromisoformat(value)
        except ValueError:
            pass
    raise MemoryValidationError(f"{name} must be a valid YYYY-MM-DD date")


def _timestamp() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _source(value) -> str:
    if not isinstance(value, str) or not _SOURCE.fullmatch(value):
        raise MemoryValidationError("invalid memory source")
    return value


def _clean_line(value, name: str) -> str:
    if not isinstance(value, str) or _LINE_BREAK.search(value) or "\0" in value:
        raise MemoryValidationError(f"{name} must be a single line")
    try:
        value.encode("utf-8")
    except UnicodeEncodeError:
        raise MemoryValidationError(f"{name} must be valid UTF-8") from None
    return value.strip().replace(r"\|", "｜").replace("|", "｜")


def _line_ending(line: str) -> str:
    return line[len(line.rstrip("\r\n")):]


def _append(text: str, line: str, newline: str = "\n") -> str:
    if text and not text.endswith(("\r", "\n")):
        text += newline
    return text + line + newline


@dataclass(frozen=True)
class _Directory:
    path: Path
    fd: int

    def checked(self, name: str) -> Path:
        if not name or name in (".", "..") or "/" in name or "\0" in name:
            raise MemoryPathError("invalid memory path component")
        path = self.path / name
        try:
            resolved = path.resolve(strict=False)
        except (OSError, RuntimeError, ValueError):
            raise MemoryPathError("memory path cannot be resolved") from None
        # Keep one physical path per managed file and member. The descriptor-relative
        # opens also reject links introduced after this check.
        if resolved != path or not resolved.is_relative_to(self.path):
            raise MemoryPathError("memory path must be inside its directory without symlinks")
        return path

    def read(self, name: str, *, tail_entries=False) -> bytes | None:
        self.checked(name)
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=self.fd)
        except FileNotFoundError:
            return None
        except OSError as error:
            if error.errno in (errno.ELOOP, errno.ENOTDIR):
                raise MemoryPathError("unsafe memory file") from None
            raise
        with os.fdopen(fd, "rb") as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise MemoryPathError("memory file must be a private regular file")
            if not tail_entries:
                return file.read()
            position = info.st_size
            fragments, prefix, overlap = [], b'', b''
            entries = []
            while position:
                size = min(position, 8192)
                position -= size
                file.seek(position)
                data = file.read(size) + overlap
                boundaries = list(re.finditer(rb'\r\n|[\n\r\v\f\x1c-\x1e]|\xc2\x85|\xe2\x80[\xa8\xa9]', data))
                # At most two unprocessed bytes join the next block. Do not
                # split a separator already recognized across that cut.
                cut = min(2, len(data)) if position else 0
                for boundary in boundaries:
                    if boundary.start() < cut < boundary.end():
                        cut = boundary.start()
                        break
                overlap, right = data[:cut], len(data)
                for boundary in reversed(boundaries):
                    if boundary.start() < cut:
                        break
                    part = data[boundary.end():right]
                    fragments.append(part)
                    prefix = (part[:2] + prefix)[:2]
                    if prefix == b'- ':
                        entries.append(b''.join(reversed(fragments)).decode('utf-8', errors='replace'))
                    fragments, prefix, right = [], b'', boundary.start()
                    if len(entries) == 10:
                        break
                if len(entries) == 10:
                    break
                part = data[cut:right]
                fragments.append(part)
                prefix = (part[:2] + prefix)[:2]
            if len(entries) < 10 and prefix == b'- ':
                entries.append(b''.join(reversed(fragments)).decode('utf-8', errors='replace'))
            return '\n'.join(reversed(entries[:10])).encode('utf-8')


def _open_child(parent: _Directory, name: str) -> _Directory:
    path = parent.checked(name)
    try:
        fd = _open_existing_directory(name, parent.fd)
    except FileNotFoundError:
        try:
            os.mkdir(name, mode=0o700, dir_fd=parent.fd)
        except FileExistsError:
            pass
        else:
            os.fsync(parent.fd)
        fd = _open_existing_directory(name, parent.fd)
    return _Directory(path, fd)


def _open_existing_directory(name: str, parent_fd: int) -> int:
    try:
        return os.open(name, _DIRECTORY_FLAGS, dir_fd=parent_fd)
    except OSError as error:
        if error.errno in (errno.ELOOP, errno.ENOTDIR):
            raise MemoryPathError("unsafe memory directory") from None
        raise


@contextmanager
def _open_root(path: Path):
    directory = _Directory(Path(path.anchor), os.open(path.anchor, _DIRECTORY_FLAGS))
    try:
        for name in path.parts[1:]:
            child = _open_child(directory, name)
            os.close(directory.fd)
            directory = child
        yield directory
    finally:
        os.close(directory.fd)


@dataclass(frozen=True)
class _Write:
    directory: _Directory
    name: str
    before: bytes | None
    after: bytes


def _stage(directory: _Directory, data: bytes) -> str:
    name = f".oha-memory-{uuid4().hex}.tmp"
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory.fd)
    try:
        with os.fdopen(fd, "wb") as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(data)
            file.flush()
            os.fsync(file.fileno())
    except BaseException:
        os.unlink(name, dir_fd=directory.fd)
        raise
    return name


def _atomic_rename(directory: _Directory, first: str, second: str, *, exchange: bool) -> None:
    # renameatx_np is the descriptor-relative form of Darwin's renamex_np.
    # Both systems use flag 2 for swapping. Darwin's RENAME_EXCL is 4 and
    # Linux's RENAME_NOREPLACE is 1.
    libc = ctypes.CDLL(None, use_errno=True)
    api, exclusive = {"darwin": ("renameatx_np", 4), "linux": ("renameat2", 1)}.get(sys.platform, ("", 0))
    rename = getattr(libc, api, None)
    if rename is None:
        raise OSError(errno.ENOTSUP, "atomic memory rename unavailable")
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    flag = 2 if exchange else exclusive
    if rename(directory.fd, os.fsencode(first), directory.fd, os.fsencode(second), flag) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def _atomic_swap(directory: _Directory, first: str, second: str) -> None:
    _atomic_rename(directory, first, second, exchange=True)


def _keep_conflict(directory: _Directory, temporary: str) -> None:
    name = f".oha-memory-conflict-{uuid4().hex}.md"
    os.rename(temporary, name, src_dir_fd=directory.fd, dst_dir_fd=directory.fd)
    os.fsync(directory.fd)


def _matches(directory: _Directory, name: str, expected: bytes) -> bool:
    try:
        return directory.read(name) == expected
    except (OSError, MemoryPathError):
        return False


def _unlink_temporary(directory: _Directory, name: str) -> None:
    try:
        os.unlink(name, dir_fd=directory.fd)
    except FileNotFoundError:
        pass


def _replace_file(write: _Write, temporary: str) -> None:
    directory = write.directory
    directory.checked(write.name)
    if write.before is None:
        # Publish a new file without clobbering a name that appeared after the check.
        try:
            _atomic_rename(directory, temporary, write.name, exchange=False)
        except FileExistsError:
            raise _DiskChanged("memory appeared during publication") from None
        return

    try:
        _atomic_swap(directory, temporary, write.name)
    except FileNotFoundError:
        raise _DiskChanged("memory disappeared during publication") from None
    if _matches(directory, temporary, write.before):
        return
    try:
        _atomic_swap(directory, temporary, write.name)
    except OSError:
        _keep_conflict(directory, temporary)
        raise _DiskChanged("memory changed again during publication") from None
    if not _matches(directory, temporary, write.after):
        _keep_conflict(directory, temporary)
    os.fsync(directory.fd)
    raise _DiskChanged("memory changed during publication")


def _rollback(writes: list[_Write]) -> None:
    for write in reversed(writes):
        directory = write.directory
        try:
            if directory.read(write.name) != write.after:
                continue
            if write.before is None:
                # Subtract a newly created file, inspecting the exact displaced
                # bytes. If an editor won the race, restore its version without
                # claiming a name that another editor has since replaced.
                temporary = _stage(directory, b"")
                try:
                    os.rename(write.name, temporary, src_dir_fd=directory.fd, dst_dir_fd=directory.fd)
                    if not _matches(directory, temporary, write.after):
                        try:
                            _atomic_rename(directory, temporary, write.name, exchange=False)
                        except OSError:
                            _keep_conflict(directory, temporary)
                finally:
                    _unlink_temporary(directory, temporary)
            else:
                undo = _Write(directory, write.name, write.after, write.before)
                temporary = _stage(directory, undo.after)
                try:
                    _replace_file(undo, temporary)
                finally:
                    _unlink_temporary(directory, temporary)
            os.fsync(directory.fd)
        except (OSError, MemoryPathError):
            # Keep any competing editor version and continue restoring the other files.
            continue


class MemoryWriteTransaction:
    """Hold the member lock and retain before/after bytes until the SQL transaction settles."""

    def __init__(self):
        self.stack = ExitStack()
        self.writes: list[_Write] = []

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, traceback):
        try:
            if exc is not None:
                _rollback(self.writes)
        finally:
            self.stack.close()


def _publish(writes: list[_Write], verify=None) -> None:
    staged = []
    published = []
    try:
        for write in writes:
            staged.append((write, _stage(write.directory, write.after)))
        if verify is not None:
            verify(published=False)
        for write, temporary in staged:
            if write.directory.read(write.name) != write.before:
                raise _DiskChanged("memory changed during publication")
            _replace_file(write, temporary)
            published.append(write)
            _unlink_temporary(write.directory, temporary)
            os.fsync(write.directory.fd)
        if verify is not None:
            verify(published=True)
    except (OSError, MemoryPathError):
        _rollback(published)
        raise
    finally:
        for write, temporary in staged:
            _unlink_temporary(write.directory, temporary)


def _template(doc_type: str, slug: str, member_id: str | None) -> bytes:
    owner = f'member_id: "{member_id}"\n' if member_id is not None else ""
    return (
        f'---\nschema_version: "{SCHEMA_VERSION}"\nmember_slug: "{slug}"\n'
        + owner + f'doc_type: "{doc_type}"\nrevision: 0\nupdated_at: "{_timestamp()}"\n'
        f'updated_by: "mac-ui"\n---\n\n{TITLES[doc_type]}\n\n'
        + "\n\n".join(SECTIONS[doc_type].values()) + "\n"
    ).encode("utf-8")


_FRONTMATTER_PAIR = re.compile(r"""(?P<key>[\w-]+|'(?:[^']|'')*'|"(?:[^"\\]|\\.)*")[ \t]*:[ \t]+(?P<value>.*)""")
_FRONTMATTER_SCALAR = re.compile(r"""(?P<token>'(?:[^']|'')*'|"(?:[^"\\]|\\.)*")(?=[ \t]|$)(?:[ \t]+(?:\#.*)?)?""")
_YAML_ESCAPE = re.compile(r"\\(?:x[0-9a-fA-F]{2}|u[0-9a-fA-F]{4}|U[0-9a-fA-F]{8}|.)")
_YAML_ESCAPES = {
    "0": "\0", "a": "\a", "b": "\b", "t": "\t", "n": "\n", "v": "\v", "f": "\f", "r": "\r",
    "e": "\x1b", " ": " ", '"': '"', "/": "/", "\\": "\\",
    "N": "\x85", "_": "\xa0", "L": "\u2028", "P": "\u2029",
}


def _quoted_scalar(token: str) -> str:
    if token.startswith("'"):
        return token[1:-1].replace("''", "'")

    def unescape(match):
        escape = match[0][1:]
        if len(escape) > 1:
            return chr(int(escape[1:], 16))
        return _YAML_ESCAPES[escape]

    value = _YAML_ESCAPE.sub(unescape, token[1:-1])
    value.encode("utf-8")
    return value


def _flat_yaml(header: str) -> tuple[dict, dict]:
    """Parse single-line scalars and record spans for lossless in-place edits."""
    values, spans = {}, {}
    offset = 0
    for line in header.splitlines(keepends=True):
        text = line.rstrip("\r\n")
        if any(ord(char) < 32 and char != "\t" for char in text):
            raise ValueError()
        if not text.strip() or text.lstrip().startswith("#"):
            offset += len(line)
            continue
        pair = _FRONTMATTER_PAIR.fullmatch(text)
        if pair is None:
            raise ValueError()
        key = pair["key"]
        if key.startswith(("'", '"')):
            key = _quoted_scalar(key)
        if key in values:
            raise ValueError()

        raw = pair["value"]
        if raw.startswith(("'", '"')):
            quoted = _FRONTMATTER_SCALAR.fullmatch(raw)
            if quoted is None:
                raise ValueError()
            token = quoted["token"]
            value = _quoted_scalar(token)
            style = token[0]
        else:
            token = re.split(r"[ \t]+#", raw, maxsplit=1)[0].rstrip()
            if (not token or token[0] in "#!&*[]{}|>@`%," or token in {"-", "?", ":"}
                    or re.search(r"^[-?:][ \t]|:(?:[ \t]|$)", token)):
                raise ValueError()
            value = token
            style = None
            if re.fullmatch(r"[+-]?[0-9]+", token):
                value = int(token)
        values[key] = value
        start = offset + pair.start("value")
        spans[key] = (start, start + len(token), style)
        offset += len(line)
    return values, spans


def _frontmatter(header: str, slug: str, doc_type: str, member_id: str | None) -> tuple[dict, dict]:
    try:
        values, spans = _flat_yaml(header)
        required = ("schema_version", "member_slug", "doc_type", "revision", "updated_at", "updated_by")
        if member_id is not None and "member_id" in values and values["member_id"] != member_id:
            raise MemoryPathError("memory belongs to a different member")
        metadata = {key: values[key] for key in required}
        if "member_id" in values:
            metadata["member_id"] = values["member_id"]
        timestamp = datetime.fromisoformat(metadata["updated_at"])
        if (metadata["schema_version"] != SCHEMA_VERSION or metadata["member_slug"] != slug
                or metadata["doc_type"] != doc_type or type(metadata["revision"]) is not int
                or metadata["revision"] < 0 or timestamp.utcoffset() is None):
            raise ValueError()
        metadata["updated_at"] = timestamp.isoformat()
        _source(metadata["updated_by"])
        return metadata, {key: spans[key] for key in ("revision", "updated_at", "updated_by")}
    except (KeyError, TypeError, ValueError, OverflowError, MemoryValidationError):
        raise MemoryFormatError(f"{doc_type}.md has invalid YAML frontmatter") from None


@dataclass(frozen=True)
class _Entry:
    entry_id: str
    doc_type: str
    section: str | None
    fact: str
    valid_from: date
    expires_at: date | None
    status: str
    source: str

    def project(self) -> dict:
        return dict(entry_id=self.entry_id, doc_type=self.doc_type, section=self.section, fact=self.fact,
                    valid_from=self.valid_from.isoformat(),
                    expires_at=self.expires_at.isoformat() if self.expires_at is not None else None,
                    status=self.status, source=self.source)

    def markdown(self) -> str:
        marker = f"\x60[{self.entry_id}]\x60"
        expires = self.expires_at.isoformat() if self.expires_at is not None else "长期"
        return (f"- {marker} **{self.fact}** | 生效: {self.valid_from.isoformat()} | 过期: {expires}"
                f" | 状态: {self.status} | 来源: {self.source}")

    def expired(self, today: date) -> bool:
        return self.expires_at is not None and self.expires_at < today


def _parse_entry(line: str, prefix: re.Match, doc_type: str, section: str | None) -> _Entry:
    body = _ENTRY_BODY.fullmatch(line, prefix.end())
    if body is None:
        raise MemoryValidationError("invalid memory entry syntax")
    fact = body["fact"]
    valid_from = _local_date(body["valid_from"], "valid_from")
    expires_at = None if body["expires_at"] == "长期" else _local_date(body["expires_at"], "expires_at")
    if (not 1 <= len(fact) <= 160 or not fact.strip() or "\0" in fact
            or re.search(r"(?<!\\)\|", fact) or (expires_at is not None and expires_at < valid_from)
            or (doc_type == "active_context" and expires_at is None)
            or (doc_type == "profile" and body["status"] != "confirmed")):
        raise MemoryValidationError("invalid memory entry fields")
    return _Entry(prefix["entry_id"], doc_type, section, fact.replace(r"\|", "|"),
                  valid_from, expires_at, body["status"], _source(body["source"]))


@dataclass
class _Document:
    doc_type: str
    before: bytes | None
    warnings: list[str] = field(default_factory=list)
    entries: dict[int, _Entry] = field(default_factory=dict)
    entry_ids: set[str] = field(default_factory=set)
    headings: dict[int, str | None] = field(default_factory=dict)
    raw_lines: dict[int, str] = field(default_factory=dict)
    frontmatter: dict | None = None
    metadata_spans: dict = field(default_factory=dict)
    opening: str = ""
    header: str = ""
    closing: str = ""
    body: list[str] = field(default_factory=list)
    open_literal: tuple[int, str] | None = None

    @property
    def name(self) -> str:
        return f"{self.doc_type}.md"

    @property
    def newline(self) -> str:
        return _line_ending(self.opening)

    @classmethod
    def parse(cls, doc_type: str, slug: str, data: bytes | None, member_id: str | None) -> _Document:
        document = cls(doc_type, data)
        try:
            lines = StringIO((data or b"").decode("utf-8"), newline="").readlines()
        except UnicodeDecodeError:
            document.warnings.append(f"{document.name} is not valid UTF-8")
            return document
        if not lines or lines[0].removeprefix("\ufeff").rstrip("\r\n") != "---":
            document.warnings.append(f"{document.name} has no YAML frontmatter")
            return document
        end = next((i for i, line in enumerate(lines[1:], 1) if line.rstrip("\r\n") in ("---", "...")), None)
        if end is None:
            document.warnings.append(f"{document.name} has unclosed YAML frontmatter")
            return document
        document.opening, document.closing = lines[0], lines[end]
        document.header = "".join(lines[1:end])
        document.body = lines[end + 1:]
        try:
            document.frontmatter, document.metadata_spans = _frontmatter(document.header, slug, doc_type, member_id)
        except MemoryFormatError as error:
            document.warnings.append(str(error))
            return document
        document.scan()
        return document

    def scan(self) -> None:
        section = None
        headings = {title: section for section, title in SECTIONS[self.doc_type].items()}
        literal = None
        for index, line in enumerate(self.body):
            text = line.rstrip("\r\n")
            fence_line = _FENCE.fullmatch(text)
            if literal is not None:
                _, closer = literal
                if closer == "-->":
                    if closer in text:
                        literal = None
                elif fence_line and fence_line[1].startswith(closer) and not fence_line[2].strip():
                    literal = None
            elif fence_line:
                literal = (index, fence_line[1])
            elif prefix := _ENTRY_PREFIX.match(text):
                self.entry_ids.add(prefix["entry_id"])
                try:
                    self.entries[index] = _parse_entry(text, prefix, self.doc_type, section)
                except MemoryValidationError:
                    self.warnings.append(f"{self.name} has an invalid entry on body line {index + 1}")
                continue
            elif "<!--" in text and "-->" not in text.split("<!--", 1)[1]:
                literal = (index, "-->")
            elif _HEADING.match(text):
                section = headings.get(text)
                self.headings[index] = section
                if section is not None or text == TITLES[self.doc_type]:
                    continue
            self.raw_lines[index] = line
        self.open_literal = literal

    def project(self, today: date, include_expired: bool) -> dict:
        sections = {section: [] for section in SECTIONS[self.doc_type]}
        unsectioned = []
        raw_blocks = []
        if self.frontmatter is None:
            return dict(frontmatter=None, sections=sections, unsectioned_entries=unsectioned,
                        raw_user_blocks=raw_blocks, read_only=True, ownership_unverified=True,
                        raw_text=(self.before or b"").decode("utf-8", errors="replace"))
        previous = -2
        for index, line in self.raw_lines.items():
            if index != previous + 1:
                raw_blocks.append("")
            raw_blocks[-1] += line
            previous = index
        for entry in self.entries.values():
            if self.doc_type == "active_context" and entry.expired(today) and not include_expired:
                continue
            sections.get(entry.section, unsectioned).append(entry.project())
        return dict(frontmatter=self.frontmatter, sections=sections, unsectioned_entries=unsectioned,
                    raw_user_blocks=[block for block in raw_blocks if block.strip()], read_only=False)

    def add(self, entry: _Entry) -> None:
        headers = [index for index, section in self.headings.items() if section == entry.section]
        line = entry.markdown() + self.newline
        if not headers:
            if self.body:
                self.body[-1] = _append(self.body[-1], "", self.newline)
            if self.open_literal is not None:
                self.body.append(self.open_literal[1] + self.newline + self.newline)
            self.body.extend((SECTIONS[self.doc_type][entry.section] + self.newline, line))
            return
        start = headers[-1]
        stop = next((index for index in self.headings if index > start), len(self.body))
        last_entry = max((index for index in self.entries if start < index < stop), default=None)
        if last_entry is not None:
            stop = last_entry + 1
        else:
            if self.open_literal is not None:
                stop = min(stop, self.open_literal[0])
            while stop > start + 1 and not self.body[stop - 1].strip():
                stop -= 1
        if not _line_ending(self.body[stop - 1]):
            self.body[stop - 1] += self.newline
        self.body.insert(stop, line)

    def serialize(self, timestamp: str, source: str, member_id: str | None) -> tuple[bytes, int]:
        revision = self.frontmatter["revision"] + 1
        replacements = {"revision": str(revision), "updated_at": json.dumps(timestamp), "updated_by": json.dumps(source)}
        header = self.header
        for key, (start, end, style) in sorted(self.metadata_spans.items(), key=lambda item: item[1][0], reverse=True):
            ending = _line_ending(header[start:end]) if style in ("|", ">") else ""
            header = header[:start] + replacements[key] + ending + header[end:]
        if member_id is not None and "member_id" not in self.frontmatter:
            header = f'member_id: "{member_id}"{self.newline}' + header
        return (self.opening + header + self.closing + "".join(self.body)).encode("utf-8"), revision


@dataclass
class _Member:
    directory: _Directory
    archive: _Directory
    docs: dict[str, _Document]
    changelog: bytes
    member_id: str | None
    transaction: MemoryWriteTransaction | None

    @property
    def etag(self) -> str:
        return _etag(self.docs["profile"].before, self.docs["active_context"].before)

    def require_frontmatter(self) -> None:
        for document in self.docs.values():
            if document.frontmatter is None:
                raise MemoryFormatError(document.warnings[0])

    def require_current(self, expected_etag: str | None, *, optional: bool = False) -> None:
        self.require_frontmatter()
        if expected_etag is not None or not optional:
            if not isinstance(expected_etag, str) or not expected_etag:
                raise MemoryValidationError("expected_etag is required")
            if expected_etag != self.etag:
                raise MemoryConflictError(current_etag=self.etag)

    def find(self, entry_id: str, doc_type: str | None = None) -> tuple[_Document, int, _Entry]:
        if not isinstance(entry_id, str) or re.fullmatch(_ENTRY_ID, entry_id) is None:
            raise MemoryValidationError("invalid memory entry ID")
        matches = [(document, index, entry) for document in self.docs.values()
                   if doc_type is None or document.doc_type == doc_type
                   for index, entry in document.entries.items() if entry.entry_id == entry_id]
        if not matches:
            raise MemoryNotFoundError("memory entry not found")
        if len(matches) > 1:
            raise MemoryFormatError("duplicate memory entry ID")
        return matches[0]

    def allocate_id(self, today: date) -> str:
        prefix = f"mem_{today.isoformat().replace('-', '')}_"
        ids = self.docs["profile"].entry_ids | self.docs["active_context"].entry_ids
        ids.update(re.findall(_ENTRY_ID, self.changelog.decode("utf-8", errors="replace")))
        for name in os.listdir(self.archive.fd):
            if _ARCHIVE.fullmatch(name):
                data = self.archive.read(name) or b""
                for line in data.decode("utf-8", errors="replace").splitlines():
                    if match := _ENTRY_PREFIX.match(line):
                        ids.add(match["entry_id"])
        try:
            highest = max((int(entry_id[len(prefix):]) for entry_id in ids if entry_id.startswith(prefix)), default=0)
        except ValueError:
            raise MemoryFormatError("invalid memory entry ID sequence") from None
        return f"{prefix}{highest + 1:02d}"

    def archive_writes(self, entries: list[tuple[str, str]], reason: str | None = None) -> list[_Write]:
        months = {}
        for month, line in entries:
            months.setdefault(month, []).append(line)
        writes = []
        for month, lines in months.items():
            name = f"{month}.md"
            before = self.archive.read(name)
            block = f"# 记忆归档 {month}\n".encode("utf-8") if before is None else before
            existing = set(block.splitlines())
            for line in lines:
                encoded = line.encode("utf-8")
                if encoded in existing:
                    continue
                if block and not block.endswith(b"\n"):
                    block += b"\n"
                block += encoded + b"\n"
                if reason:
                    block += f"  > 归档原因：{reason}\n".encode("utf-8")
                existing.add(encoded)
            if block != before:
                writes.append(_Write(self.archive, name, before, block))
        return writes

    def commit(self, documents: list[_Document], action: str, detail: str, source: str,
               *, archive_writes: list[_Write] | None = None) -> dict:
        timestamp = _timestamp()
        contents = {doc_type: doc.before for doc_type, doc in self.docs.items()}
        revisions = {}
        writes = list(archive_writes or ())
        for document in documents:
            data, revision = document.serialize(timestamp, source, self.member_id)
            contents[document.doc_type] = data
            revisions[document.doc_type] = revision
            writes.append(_Write(self.directory, document.name, document.before, data))
        for doc_type, data in contents.items():
            if len(data) > BUDGETS[doc_type]:
                raise MemoryBudgetExceededError(doc_type, len(data))
        log_line = f"- {timestamp} | {source[:80]} | {action} | {detail[:100]}\n".encode("utf-8")
        separator = b"\n" if self.changelog and not self.changelog.endswith(b"\n") else b""
        writes.append(_Write(self.directory, CHANGELOG, self.changelog, self.changelog + separator + log_line))
        next_etag = _etag(contents["profile"], contents["active_context"])

        def disk_etag():
            profile = self.directory.read("profile.md")
            active = self.directory.read("active_context.md")
            return _etag(profile, active)

        def verify(*, published: bool):
            if disk_etag() != (next_etag if published else self.etag):
                raise _DiskChanged("memory changed during publication")

        try:
            _publish(writes, verify)
            if self.transaction is not None:
                self.transaction.writes.extend(writes)
        except _DiskChanged:
            raise MemoryConflictError(current_etag=disk_etag()) from None
        return dict(new_etag=next_etag, revisions=revisions,
                    byte_sizes={doc_type: len(data) for doc_type, data in contents.items()}, byte_limits=BUDGETS.copy())


class MarkdownMemoryStore:
    """Read and patch a single member's local Markdown memory without a database."""

    def __init__(self, memory_root: str | Path | None = None):
        try:
            root = DEFAULT_MEMORY_ROOT if memory_root is None else Path(memory_root)
            self.memory_root = root.expanduser().resolve(strict=False)
        except (OSError, RuntimeError, TypeError, ValueError):
            raise MemoryPathError("invalid memory root") from None

    @staticmethod
    def _identity(slug: str, member_id: str | None) -> str | None:
        if not isinstance(slug, str) or not _SLUG.fullmatch(slug):
            raise MemoryPathError("invalid member slug")
        if member_id is None:
            return None
        try:
            if str(UUID(member_id)) == member_id:
                return f"{slug}-{member_id[:8]}"
        except (ValueError, AttributeError, TypeError):
            pass
        raise MemoryPathError("invalid member ID")

    @staticmethod
    def _check_deleted(root: _Directory, slug: str, member_id: str | None) -> None:
        if member_id is None:
            return
        try:
            deleted_fd = _open_existing_directory(".deleted", root.fd)
        except FileNotFoundError:
            return
        try:
            pattern = re.compile(re.escape(slug) + r"-[0-9a-f]{8}")
            if any(pattern.fullmatch(name) for name in os.listdir(deleted_fd)):
                raise MemoryPathError("member memory has been archived")
        finally:
            os.close(deleted_fd)

    @contextmanager
    def _member(self, slug: str, member_id: str | None, transaction: MemoryWriteTransaction | None = None, *, preview=False):
        self._identity(slug, member_id)
        with _open_root(self.memory_root) as root:
            fcntl.flock(root.fd, fcntl.LOCK_EX)
            try:
                self._check_deleted(root, slug, member_id)
                if root.read("MEMORY_SPEC.md") is None:
                    _publish([_Write(root, "MEMORY_SPEC.md", None, MEMORY_SPEC.encode("utf-8"))])
                directory = _open_child(root, slug)
            finally:
                fcntl.flock(root.fd, fcntl.LOCK_UN)
            try:
                fcntl.flock(directory.fd, fcntl.LOCK_EX)
                self._check_deleted(root, slug, member_id)
                data = {doc_type: directory.read(f"{doc_type}.md") for doc_type in SECTIONS}
                docs = {doc_type: _Document.parse(doc_type, slug, contents, member_id)
                        for doc_type, contents in data.items()}
                changelog = directory.read(CHANGELOG, tail_entries=preview)
                archive = _open_child(directory, "archive")
                try:
                    if changelog is None:
                        writes = []
                        for doc_type, existing in data.items():
                            if existing is None:
                                template = _template(doc_type, slug, member_id)
                                writes.append(_Write(directory, f"{doc_type}.md", None, template))
                                docs[doc_type] = _Document.parse(doc_type, slug, template, member_id)
                        changelog = CHANGELOG_HEADER.encode("utf-8")
                        writes.append(_Write(directory, CHANGELOG, None, changelog))
                        _publish(writes)
                        if transaction is not None:
                            transaction.writes.extend(writes)
                    yield _Member(directory, archive, docs, changelog, member_id, transaction)
                finally:
                    os.close(archive.fd)
            finally:
                os.close(directory.fd)

    def _write_member(self, slug, member_id, transaction):
        context = self._member(slug, member_id, transaction)
        return context if transaction is None else nullcontext(transaction.stack.enter_context(context))

    def archive_deleted_member_files(self, slug: str, member_id: str) -> None:
        identity = self._identity(slug, member_id)
        with _open_root(self.memory_root) as root, ExitStack() as stack:
            fcntl.flock(root.fd, fcntl.LOCK_EX)
            deleted = _open_child(root, ".deleted")
            stack.callback(os.close, deleted.fd)
            try:
                directory = _Directory(root.checked(slug), _open_existing_directory(slug, root.fd))
            except FileNotFoundError:
                destination = _open_child(deleted, identity)
                os.close(destination.fd)
                return
            stack.callback(os.close, directory.fd)
            fcntl.flock(directory.fd, fcntl.LOCK_EX)
            for doc_type in SECTIONS:
                _Document.parse(doc_type, slug, directory.read(f"{doc_type}.md"), member_id)
            destination = _open_child(deleted, identity)
            stack.callback(os.close, destination.fd)

            def move_managed(source, target, names):
                for name in names:
                    if source.read(name) is None:
                        continue
                    if target.read(name) is not None:
                        raise MemoryPathError("deleted memory archive already contains this file")
                    os.rename(name, name, src_dir_fd=source.fd, dst_dir_fd=target.fd)
                os.fsync(target.fd)
                os.fsync(source.fd)

            source_archive_path = directory.checked("archive")
            try:
                source_archive = _Directory(source_archive_path, _open_existing_directory("archive", directory.fd))
            except FileNotFoundError:
                source_archive = None
            if source_archive is not None:
                stack.callback(os.close, source_archive.fd)
                target_archive = _open_child(destination, "archive")
                stack.callback(os.close, target_archive.fd)
                move_managed(source_archive, target_archive,
                             (name for name in os.listdir(source_archive.fd) if _ARCHIVE.fullmatch(name)))
                if not os.listdir(source_archive.fd):
                    os.rmdir("archive", dir_fd=directory.fd)
            move_managed(directory, destination, (*(f"{name}.md" for name in SECTIONS), CHANGELOG))

    def get_member_memory(self, member_slug, *, include_expired=False, today=None, member_id: str | None = None,
                          fail_closed_on_corrupt: bool = False) -> dict:
        day = _local_date(today, "today", default=date.today())
        with self._member(member_slug, member_id, preview=True) as member:
            if fail_closed_on_corrupt:
                member.require_frontmatter()
            documents = {name: doc.project(day, include_expired) for name, doc in member.docs.items()}
            return dict(
                disk_path=str(member.directory.path), member_slug=member_slug, etag=member.etag, **documents,
                expired_pending_count=sum(entry.expired(day) for entry in member.docs["active_context"].entries.values()),
                freeform_notes_present=any(doc["raw_user_blocks"] or doc.get("raw_text") for doc in documents.values()),
                byte_sizes={name: len(doc.before or b"") for name, doc in member.docs.items()},
                parse_warnings=[warning for doc in member.docs.values() for warning in doc.warnings],
                changelog_preview=[line for line in member.changelog.decode("utf-8", errors="replace").splitlines()
                                   if line.startswith("- ")][-10:],
            )

    def upsert_memory_entry(self, member_slug, *, doc_type, section, fact, expected_etag, entry_id=None,
                            valid_from=None, expires_at=None, status=None, source="agent:personal", today=None,
                            member_id: str | None = None, transaction: MemoryWriteTransaction | None = None) -> dict:
        day = _local_date(today, "today", default=date.today())
        source = _source(source)
        if not isinstance(doc_type, str) or not isinstance(section, str) or section not in SECTIONS.get(doc_type, {}):
            raise MemoryValidationError("invalid memory document or section")
        fact = _clean_line(fact, "fact")
        if not 1 <= len(fact) <= 160:
            raise MemoryValidationError("memory fact must contain 1 to 160 characters", code="invalid_entry_length")
        required_status = "proposed" if section == "proposed" else "confirmed"
        if status is not None and status != required_status:
            raise MemoryValidationError("memory status does not match its section")
        with self._write_member(member_slug, member_id, transaction) as member:
            member.require_current(expected_etag)
            document = member.docs[doc_type]
            previous = None
            if entry_id is not None:
                _, index, previous = member.find(entry_id, doc_type)
                if previous.section != section and section in document.headings.values():
                    raise MemoryValidationError("entry belongs to another memory section")
            start = _local_date(valid_from, "valid_from", default=previous.valid_from if previous else day)
            expires = None
            if doc_type != "profile" or expires_at != "长期":
                expires = _local_date(expires_at, "expires_at", default=previous.expires_at if previous else None)
            if expires is None and required_status == "proposed":
                try:
                    expires = max(day, start) + timedelta(days=14)
                except OverflowError:
                    raise MemoryValidationError("proposal expiry exceeds the supported date range") from None
            if expires is None and doc_type == "active_context":
                raise MemoryValidationError("active memory requires an expiration date")
            if expires is not None and expires < start:
                raise MemoryValidationError("expires_at precedes valid_from")
            entry = _Entry(entry_id or member.allocate_id(day), doc_type, section, fact,
                           start, expires, required_status, source)
            if previous is None:
                document.add(entry)
            else:
                entry = replace(entry, section=previous.section)
                document.body[index] = entry.markdown() + _line_ending(document.body[index])
            result = member.commit([document], "upsert", f"{doc_type} | {entry.entry_id}", source)
            return dict(entry=entry.project(), revision=result["revisions"][doc_type], **result)

    def archive_memory_entry(self, member_slug, *, entry_id, expected_etag, reason=None,
                             source="agent:personal", today=None, member_id: str | None = None,
                             transaction: MemoryWriteTransaction | None = None) -> dict:
        day = _local_date(today, "today", default=date.today())
        source = _source(source)
        reason = _clean_line(reason, "reason") if reason is not None else None
        with self._write_member(member_slug, member_id, transaction) as member:
            member.require_current(expected_etag)
            document, index, entry = member.find(entry_id)
            month = day.isoformat()[:7]
            line = document.body.pop(index).rstrip("\r\n")
            writes = member.archive_writes([(month, line)], reason)
            result = member.commit([document], "archive", f"{document.doc_type} | {entry_id}", source,
                                   archive_writes=writes)
            return dict(entry=entry.project(), archived=True, archive_month=month,
                        revision=result["revisions"][document.doc_type], **result)

    def compact_member_memory(self, member_slug, *, expected_etag=None, source="agent:personal", today=None, member_id: str | None = None,
                             transaction: MemoryWriteTransaction | None = None) -> dict:
        day = _local_date(today, "today", default=date.today())
        source = _source(source)
        with self._write_member(member_slug, member_id, transaction) as member:
            member.require_current(expected_etag, optional=True)
            document = member.docs["active_context"]
            expired = {index: entry for index, entry in document.entries.items() if entry.expired(day)}
            remaining = [entry for index, entry in document.entries.items() if index not in expired]
            etag = member.etag
            if expired:
                writes = member.archive_writes([(entry.expires_at.isoformat()[:7], document.body[index].rstrip("\r\n"))
                                                for index, entry in expired.items()])
                document.body = [line for index, line in enumerate(document.body) if index not in expired]
                etag = member.commit([document], "compact", f"active_context | {len(expired)} entries", source,
                                     archive_writes=writes)["new_etag"]
            return dict(archived_count=len(expired), remaining_active_count=len(remaining),
                        pending_proposals_count=sum(entry.status == "proposed" for entry in remaining), new_etag=etag)

    def resolve_memory_proposal(self, member_slug, *, entry_id, action, expected_etag,
                                target_section="goals", source="mac-ui", today=None, member_id: str | None = None,
                                transaction: MemoryWriteTransaction | None = None) -> dict:
        day = _local_date(today, "today", default=date.today())
        source = _source(source)
        if action not in ("accept", "dismiss"):
            raise MemoryValidationError("invalid proposal resolution action")
        if action == "accept" and (not isinstance(target_section, str) or target_section not in SECTIONS["profile"]):
            raise MemoryValidationError("invalid target profile section")
        with self._write_member(member_slug, member_id, transaction) as member:
            member.require_current(expected_etag)
            active, index, proposal = member.find(entry_id, "active_context")
            if proposal.status != "proposed":
                raise MemoryValidationError("memory entry is not a proposal")
            line = active.body.pop(index).rstrip("\r\n")
            if action == "accept":
                profile = member.docs["profile"]
                entry = replace(proposal, doc_type="profile", section=target_section, status="confirmed",
                                expires_at=None, source=source, fact=proposal.fact.replace("|", "｜"))
                if entry_id in profile.entry_ids:
                    # An interrupted move may have published the profile copy already.
                    _, _, published = member.find(entry_id, "profile")
                    if replace(published, source=source) != entry:
                        raise MemoryFormatError("proposal ID already exists in profile")
                    documents = [active]
                else:
                    profile.add(entry)
                    documents = [profile, active]
                result = member.commit(documents, "accept", f"profile | {entry_id}", source)
            else:
                entry = proposal
                writes = member.archive_writes([(day.isoformat()[:7], line)], "已忽略记忆提议")
                result = member.commit([active], "dismiss", f"active_context | {entry_id}", source,
                                       archive_writes=writes)
            return dict(entry=entry.project(), action=action, **result)
