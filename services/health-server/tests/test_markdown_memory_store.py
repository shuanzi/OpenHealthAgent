from concurrent.futures import ThreadPoolExecutor
from hashlib import sha256
import json
import multiprocessing
import os
from pathlib import Path
import stat
from threading import Barrier
from uuid import uuid4

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519

from health_server import memory_store
from health_server.mac_config import FAMILY_PERSONAL_PROFILE, MacConfig, MacConfigError
from health_server.memory_store import (
    MarkdownMemoryStore,
    MemoryBudgetExceededError,
    MemoryConflictError,
    MemoryFormatError,
    MemoryNotFoundError,
    MemoryPathError,
    MemoryValidationError,
)
from health_server.relay_crypto import b64


TODAY = "2026-12-04"


@pytest.fixture
def store(tmp_path):
    return MarkdownMemoryStore(tmp_path / "memory")


def snapshot(store, **kwargs):
    return store.get_member_memory("owner", today=TODAY, **kwargs)


def add(store, *, doc_type="profile", section="goals", fact="每周安排轻量力量训练", **kwargs):
    return store.upsert_memory_entry(
        "owner", doc_type=doc_type, section=section, fact=fact,
        expected_etag=snapshot(store)["etag"], today=TODAY, **kwargs,
    )


def test_lazy_initialization_is_private_idempotent_and_member_scoped(store):
    assert not store.memory_root.exists()

    first = snapshot(store)
    owner = Path(first["disk_path"])
    profile = owner / "profile.md"
    active = owner / "active_context.md"
    assert first["etag"] == sha256(profile.read_bytes() + b"\0" + active.read_bytes()).hexdigest()
    assert list(first["profile"]["sections"]) == ["goals", "lifestyle", "preferences", "health_context", "guardrails"]
    assert list(first["active_context"]["sections"]) == ["events", "mood", "proposed"]
    assert first["profile"]["frontmatter"]["schema_version"] == "oha-memory-md-v1"
    assert first["profile"]["frontmatter"]["revision"] == 0
    assert first["parse_warnings"] == []
    assert first["freeform_notes_present"] is False
    assert first["changelog_preview"] == []
    assert stat.S_IMODE(owner.stat().st_mode) == 0o700
    assert stat.S_IMODE((owner / "archive").stat().st_mode) == 0o700
    for file in [profile, active, owner / "changelog.md", owner.parent / "MEMORY_SPEC.md"]:
        assert stat.S_IMODE(file.stat().st_mode) == 0o600
    assert snapshot(store) == first

    changed = add(store)
    assert changed["entry"]["entry_id"] == "mem_20261204_01"
    assert changed["revision"] == 1
    assert changed["new_etag"] == snapshot(store)["etag"]
    assert store.get_member_memory("other", today=TODAY)["profile"]["sections"]["goals"] == []


def test_upsert_preserves_manual_markdown_line_endings_comments_and_missing_section(store):
    entry_id = add(store)["entry"]["entry_id"]
    path = store.memory_root / "owner" / "profile.md"
    manual = "自由编辑  \n- 无编号事项\n> 自由引用\n<!-- 手写注释 -->\n\n"
    data = path.read_text()
    data = data.replace("revision: 1", "revision: 1 # 保留这个注释")
    data = data.replace("## 目标（Goals）\n", "## 目标（Goals）\n" + manual)
    data = data.replace("## 沟通与教练偏好（Preferences）\n", "")
    data = data.rstrip() + "\n手写结尾无换行"
    path.write_bytes(data.replace("\n", "\r\n").encode())
    assert snapshot(store)["freeform_notes_present"]

    add(store, fact="更新后的事实", entry_id=entry_id)
    changed = path.read_bytes()
    assert manual.replace("\n", "\r\n").encode() in changed
    assert "revision: 2 # 保留这个注释".encode() in changed
    assert changed.endswith("手写结尾无换行".encode())
    assert changed.count(b"\n") == changed.count(b"\r\n")
    add(store, section="preferences", fact="请用简短要点")
    after = path.read_bytes()
    assert after.split(b"---\r\n", 2)[2].startswith(changed.split(b"---\r\n", 2)[2])
    assert "手写结尾无换行\r\n\r\n## 沟通与教练偏好（Preferences）".encode() in after


@pytest.mark.parametrize("header", [
    b"---\nrevision: [\n---\n",
    b"---\nrevision: 1\n---\n",
    b"---\nrevision: 1\n",
    b"---\nrevision:\0 1\n---\n",
    b"\xffbroken\n",
])
def test_damaged_frontmatter_is_read_only_and_all_mutations_fail_closed(store, header):
    view = snapshot(store)
    owner = Path(view["disk_path"])
    active = owner / "active_context.md"
    malformed = header + "请保留这段手写信息\n".encode()
    active.write_bytes(malformed)
    view = snapshot(store)
    assert view["parse_warnings"]
    assert view["active_context"]["raw_text"] == malformed.decode(errors="replace")
    assert view["active_context"]["read_only"]
    etag = view["etag"]
    initial_changelog = (owner / "changelog.md").read_bytes()
    entry_id = "mem_20261204_01"

    for method, params in [
        (store.upsert_memory_entry, {"doc_type": "profile", "section": "goals", "fact": "将被拒写"}),
        (store.archive_memory_entry, {"entry_id": entry_id}),
        (store.compact_member_memory, {}),
        (store.resolve_memory_proposal, {"entry_id": entry_id, "action": "accept"}),
    ]:
        with pytest.raises(MemoryFormatError):
            method("owner", expected_etag=etag, today=TODAY, **params)
    assert active.read_bytes() == malformed
    assert (owner / "changelog.md").read_bytes() == initial_changelog


@pytest.mark.parametrize("slug", ["", ".", "..", "../owner", "other/owner", "mixedCase", "a-", "-a", "a" * 33, "a\0b"])
def test_invalid_member_slugs_never_create_directories(store, slug):
    with pytest.raises(MemoryPathError):
        store.get_member_memory(slug)
    assert not store.memory_root.exists()


@pytest.mark.parametrize("relative", ["owner", "owner/profile.md", "owner/active_context.md", "owner/changelog.md", "owner/archive", "MEMORY_SPEC.md"])
def test_rejects_symlinks_that_escape_the_intended_directory(store, tmp_path, relative):
    directory = relative in ("owner", "owner/archive")
    outside = tmp_path / "outside"
    outside.mkdir() if directory else outside.write_bytes(b"outside")
    dest = store.memory_root / relative
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.symlink_to(outside, target_is_directory=directory)

    with pytest.raises(MemoryPathError):
        snapshot(store)
    assert dest.is_symlink()
    if directory:
        assert not list(outside.iterdir())
    else:
        assert outside.read_bytes() == b"outside"


def test_rejects_cross_member_and_archive_symlinks_before_publishing(store):
    owner = Path(snapshot(store)["disk_path"])
    other = Path(store.get_member_memory("other", today=TODAY)["disk_path"])
    (store.memory_root / "alias").symlink_to(other, target_is_directory=True)
    with pytest.raises(MemoryPathError):
        store.get_member_memory("alias")

    other_profile = other / "profile.md"
    before = other_profile.read_bytes()
    target = owner / "archive" / "2026-12.md"
    target.symlink_to(other_profile)
    # Active writes allocate new IDs across archives, so the bad archive is rejected there too.
    with pytest.raises(MemoryPathError):
        add(store)
    target.unlink()
    entry_id = add(store)["entry"]["entry_id"]
    target.symlink_to(other_profile)
    etag = snapshot(store)["etag"]
    with pytest.raises(MemoryPathError):
        store.archive_memory_entry("owner", entry_id=entry_id, expected_etag=etag, today=TODAY)
    assert snapshot(store)["etag"] == etag
    assert other_profile.read_bytes() == before


def test_manual_edit_changes_etag_even_without_revision_change(store):
    before = snapshot(store)
    path = Path(before["disk_path"]) / "active_context.md"
    path.write_bytes(path.read_bytes() + b"\nmanual note\n")
    etag = snapshot(store)["etag"]
    assert etag != before["etag"]
    with pytest.raises(MemoryConflictError) as error:
        store.upsert_memory_entry("owner", doc_type="profile", section="goals", fact="轻量运动",
                                  expected_etag=before["etag"], today=TODAY)
    assert error.value.current_etag == etag


def test_missing_existing_document_uses_empty_bytes_for_etag(store):
    before = snapshot(store)
    owner = Path(before["disk_path"])
    profile = (owner / "profile.md").read_bytes()
    (owner / "active_context.md").unlink()
    current = snapshot(store)
    assert current["etag"] == sha256(profile + b"\0").hexdigest()
    assert current["active_context"]["read_only"]
    assert not (owner / "active_context.md").exists()


def test_fenced_examples_and_comment_blocks_are_never_patched(store):
    before = snapshot(store)
    profile = Path(before["disk_path"]) / "profile.md"
    example = ('<!--\n- \x60[mem_20261204_99]\x60 **用户注释** | 生效: 2026-12-04 '
               '| 过期: 长期 | 状态: confirmed | 来源: manual-edit\n-->\n')
    unfinished_example = example.replace("<!--", "~~~markdown").removesuffix("-->\n")
    profile.write_text(profile.read_text().replace("## 长期约束与防线（Guardrails）",
                                                   "## 长期约束与防线（Guardrails）\n" + example)
                       + unfinished_example)
    entry = add(store, section="guardrails")
    view = snapshot(store)
    assert example in profile.read_text()
    assert profile.read_text().endswith(unfinished_example)
    assert view["profile"]["sections"]["guardrails"] == [entry["entry"]]
    assert entry["entry"]["entry_id"] == "mem_20261204_01"


def test_failed_changelog_replace_rolls_back_archive_and_active_file(store, monkeypatch):
    initial = add(store, doc_type="active_context", section="events", expires_at=TODAY)
    before = snapshot(store)
    owner = Path(before["disk_path"])
    original_replace = memory_store._replace_file

    def fail_on_changelog(write, temporary):
        if write.name == "changelog.md":
            raise OSError("simulated write failure")
        original_replace(write, temporary)

    with monkeypatch.context() as patch:
        patch.setattr(memory_store, "_replace_file", fail_on_changelog)
        with pytest.raises(OSError, match="simulated write failure"):
            store.archive_memory_entry("owner", entry_id=initial["entry"]["entry_id"],
                                       expected_etag=before["etag"], today=TODAY)
    assert snapshot(store) == before
    assert not list((owner / "archive").iterdir())
    assert not list(owner.glob(".oha-memory-*.tmp"))


def test_editor_save_during_promotion_preserves_editor_bytes_and_rolls_back_profile(store, monkeypatch):
    proposal = add(store, doc_type="active_context", section="proposed")
    before = snapshot(store)
    owner = Path(before["disk_path"])
    active = owner / "active_context.md"
    edited = active.read_bytes() + "\n机主在提议确认期间保存的补充\n".encode()
    profile = (owner / "profile.md").read_bytes()
    original_replace = memory_store._replace_file

    def edit_after_profile(write, temporary):
        original_replace(write, temporary)
        if write.name == "profile.md":
            active.write_bytes(edited)

    with monkeypatch.context() as patch:
        patch.setattr(memory_store, "_replace_file", edit_after_profile)
        with pytest.raises(MemoryConflictError) as error:
            store.resolve_memory_proposal("owner", entry_id=proposal["entry"]["entry_id"], action="accept",
                                          expected_etag=before["etag"], today=TODAY)
    assert active.read_bytes() == edited
    assert (owner / "profile.md").read_bytes() == profile
    assert error.value.current_etag == snapshot(store)["etag"]
    assert snapshot(store)["changelog_preview"] == before["changelog_preview"]


def test_only_one_concurrent_writer_can_commit_the_same_etag(store):
    start = Barrier(2)
    etag = snapshot(store)["etag"]

    def write(fact):
        writer = MarkdownMemoryStore(store.memory_root)
        start.wait(timeout=5)
        try:
            return writer.upsert_memory_entry("owner", doc_type="profile", section="goals", fact=fact,
                                              expected_etag=etag, today=TODAY)["new_etag"]
        except MemoryConflictError as error:
            return error.current_etag

    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(write, ["轻量运动", "规律拉伸"]))
    view = snapshot(store)
    assert results == [view["etag"]] * 2
    assert len(view["profile"]["sections"]["goals"]) == len(view["changelog_preview"]) == 1


def _process_write(root, etag, start, outcomes):
    writer = MarkdownMemoryStore(root)
    start.wait(timeout=10)
    try:
        result = writer.upsert_memory_entry("owner", doc_type="profile", section="goals", fact="轻量运动",
                                            expected_etag=etag, today=TODAY)
        outcomes.put(("committed", result["new_etag"]))
    except MemoryConflictError as error:
        outcomes.put(("stale", error.current_etag))


def test_only_one_process_can_commit_the_same_etag(store):
    etag = snapshot(store)["etag"]
    context = multiprocessing.get_context("spawn")
    start = context.Barrier(2)
    outcomes = context.Queue()
    processes = [context.Process(target=_process_write, args=(store.memory_root, etag, start, outcomes))
                 for _ in range(2)]
    try:
        for process in processes:
            process.start()
        results = [outcomes.get(timeout=15) for _ in processes]
        assert sorted(kind for kind, _ in results) == ["committed", "stale"]
        assert {new_etag for _, new_etag in results} == {snapshot(store)["etag"]}
    finally:
        for process in processes:
            if process.pid is not None:
                process.join(timeout=5)
                if process.is_alive():
                    process.terminate()
                    process.join(timeout=5)
        outcomes.close()


@pytest.mark.parametrize("fact", ["", "  ", "字" * 161, "a\nb", "a\rb", "a\u2028b", "a\0b"])
def test_rejects_invalid_facts(store, fact):
    with pytest.raises(MemoryValidationError):
        add(store, fact=fact)


@pytest.mark.parametrize("options", [
    {"doc_type": "active_context", "section": "events"},
    {"doc_type": "active_context", "section": "events", "expires_at": "2026-12-31", "status": "proposed"},
    {"doc_type": "active_context", "section": "proposed", "status": "confirmed"},
    {"expires_at": "2026-11-06"},
    {"valid_from": "2026-02-30"},
    {"status": "proposed"},
    {"source": "agent:has spaces"},
])
def test_validates_memory_dates_status_and_source(store, options):
    before = snapshot(store)
    with pytest.raises(MemoryValidationError):
        add(store, **options)
    assert snapshot(store) == before


def test_updates_preserve_dates_while_allowing_explicit_long_term_setting(store):
    initial = add(store, valid_from="2026-12-01", expires_at="2026-12-08")
    entry_id = initial["entry"]["entry_id"]
    updated = add(store, entry_id=entry_id, fact="字" * 160)["entry"]
    assert updated["valid_from"] == "2026-12-01"
    assert updated["expires_at"] == "2026-12-08"
    assert add(store, entry_id=entry_id, expires_at="长期")["entry"]["expires_at"] is None


@pytest.mark.parametrize("doc_type,section,limit", [
    ("profile", "goals", 16384),
    ("active_context", "mood", 12288),
])
def test_enforces_utf8_budget_without_partial_write(store, doc_type, section, limit):
    first = snapshot(store)
    path = Path(first["disk_path"]) / f"{doc_type}.md"
    contents = path.read_bytes()
    path.write_bytes(contents + "字".encode() * ((limit - len(contents)) // 3))
    before = snapshot(store)
    kwargs = {"expires_at": "2026-12-15"} if doc_type == "active_context" else {}
    with pytest.raises(MemoryBudgetExceededError):
        add(store, doc_type=doc_type, section=section, **kwargs)
    assert snapshot(store) == before


def test_compaction_preserves_review_dates_and_moves_only_strictly_expired_active_items(store):
    add(store, expires_at="2026-12-02", valid_from="2026-11-29")
    november = add(store, doc_type="active_context", section="events",
                   expires_at="2026-11-30", valid_from="2026-11-29")["entry"]["entry_id"]
    december = add(store, doc_type="active_context", section="mood",
                   expires_at="2026-12-03", valid_from="2026-11-29")["entry"]["entry_id"]
    add(store, doc_type="active_context", section="events", expires_at=TODAY)
    proposal = add(store, doc_type="active_context", section="proposed")["entry"]
    assert proposal["expires_at"] == "2026-12-18"
    assert proposal["status"] == "proposed"

    before = snapshot(store)
    assert before["expired_pending_count"] == 2
    assert len(before["profile"]["sections"]["goals"]) == 1
    assert len(before["active_context"]["sections"]["events"]) == 1
    assert len(snapshot(store, include_expired=True)["active_context"]["sections"]["events"]) == 2
    result = store.compact_member_memory("owner", today=TODAY)
    assert result["archived_count"] == 2
    assert result["remaining_active_count"] == 2
    assert result["pending_proposals_count"] == 1
    assert snapshot(store)["etag"] == result["new_etag"]
    assert snapshot(store)["expired_pending_count"] == 0
    archive = Path(before["disk_path"]) / "archive"
    assert november in (archive / "2026-11.md").read_text()
    assert december in (archive / "2026-12.md").read_text()
    assert add(store)["entry"]["entry_id"] == "mem_20261204_06"
    assert store.compact_member_memory("owner", today=TODAY)["archived_count"] == 0


def test_archive_and_proposal_lifecycle_keep_ids_and_audit_metadata(store):
    proposal = add(store, doc_type="active_context", section="proposed", fact="固定拉伸 | 轻松散步")
    entry_id = proposal["entry"]["entry_id"]
    accepted = store.resolve_memory_proposal(
        "owner", entry_id=entry_id, action="accept", expected_etag=proposal["new_etag"],
        target_section="lifestyle", today=TODAY,
    )
    assert accepted["entry"]["entry_id"] == entry_id
    assert accepted["entry"]["fact"] == "固定拉伸 ｜ 轻松散步"
    assert accepted["entry"]["status"] == "confirmed"
    assert accepted["entry"]["expires_at"] is None
    current = snapshot(store)
    assert current["profile"]["sections"]["lifestyle"] == [accepted["entry"]]
    assert current["active_context"]["sections"]["proposed"] == []

    archived = store.archive_memory_entry(
        "owner", entry_id=entry_id, expected_etag=current["etag"], reason="计划调整", today=TODAY,
    )
    with pytest.raises(MemoryNotFoundError):
        store.archive_memory_entry("owner", entry_id=entry_id, expected_etag=archived["new_etag"], today=TODAY)
    next_proposal = add(store, doc_type="active_context", section="proposed")
    assert next_proposal["entry"]["entry_id"] == "mem_20261204_02"
    store.resolve_memory_proposal("owner", entry_id=next_proposal["entry"]["entry_id"], action="dismiss",
                                  expected_etag=next_proposal["new_etag"], today=TODAY)
    current = snapshot(store)
    assert current["active_context"]["sections"]["proposed"] == []
    archived_text = (Path(current["disk_path"]) / "archive" / "2026-12.md").read_text()
    assert "计划调整" in archived_text
    assert "mem_20261204_02" in archived_text
    assert all("固定拉伸" not in row and len(row.encode()) <= 256 for row in current["changelog_preview"])


def _mac_mapping(tmp_path, *, family):
    purposes = ("warehouse", "recipient", "receipt", "consumer", "admin" if family else "worker")
    ids = {purpose: str(uuid4()) for purpose in purposes}
    warehouse_id = str(uuid4())
    pairings = []
    if not family:
        keys = {f"{kind}_public": b64(ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw())
                for kind in ("device", "receipt", "recipient")}
        pairings.append(dict(warehouse_id=warehouse_id, device_id=str(uuid4()), pairing_epoch=str(uuid4()),
                             recipient_key_id=ids["recipient"], receipt_key_id=ids["receipt"],
                             device_signing_key_id=str(uuid4()), **keys))
    return dict(profile=FAMILY_PERSONAL_PROFILE if family else "relay-mac-synthetic",
                synthetic_only=not family, root=str(tmp_path), warehouse_id=warehouse_id, key_ids=ids,
                consumer_principal_id=str(uuid4()), relay_origin="https://relay.example.test",
                helper="/tmp/Bridge.app/Contents/MacOS/Bridge", port=18887, pairings=pairings)


def test_family_only_mac_config_option_expands_home_and_resolves_symlink(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    data = _mac_mapping(tmp_path, family=True)
    path = tmp_path / "owner.json"
    path.write_text(json.dumps(data | {"memory_root": None}))
    assert MacConfig.read(path).resolve_memory_root() == tmp_path / "Library/Application Support/OpenHealthAgent/memory"
    vault = tmp_path / "vault"
    vault.mkdir()
    (tmp_path / "alias").symlink_to(vault, target_is_directory=True)
    config = MacConfig.from_mapping(data | {"memory_root": "~/alias/memory"})
    assert config.memory_root == "~/alias/memory"
    assert config.resolve_memory_root() == vault.resolve() / "memory"

    legacy = _mac_mapping(tmp_path, family=False)
    assert MacConfig.from_mapping(legacy).memory_root is None
    assert MacConfig.from_mapping(legacy | {"memory_root": None}).memory_root is None
    for value in ("~/memory", "", "/tmp/mem"):
        with pytest.raises(MacConfigError):
            MacConfig.from_mapping(legacy | {"memory_root": value})
    for value in (False, [], "", " \t", "a\0b"):
        with pytest.raises(MacConfigError):
            MacConfig.from_mapping(data | {"memory_root": value})


@pytest.mark.parametrize("second_editor_save", [False, True])
def test_editor_atomic_save_after_preflight_restores_displaced_bytes(store, monkeypatch, second_editor_save):
    before = snapshot(store)
    owner = Path(before["disk_path"])
    profile = owner / "profile.md"
    initial = profile.read_bytes()
    first_save = initial + b"\nfirst editor save\n"
    second_save = initial + b"\nsecond editor save\n"
    original_swap = memory_store._atomic_swap
    exchanges = 0

    def save_then_swap(directory, temporary, name):
        nonlocal exchanges
        if name == "profile.md":
            exchanges += 1
            if exchanges == 1 or (exchanges == 2 and second_editor_save):
                editor_temp = owner / "editor-save.tmp"
                editor_temp.write_bytes(first_save if exchanges == 1 else second_save)
                editor_temp.replace(profile)
        original_swap(directory, temporary, name)

    monkeypatch.setattr(memory_store, "_atomic_swap", save_then_swap)
    with pytest.raises(MemoryConflictError) as error:
        add(store)
    assert exchanges == 2
    assert profile.read_bytes() == first_save
    assert error.value.current_etag == snapshot(store)["etag"]
    assert snapshot(store)["changelog_preview"] == before["changelog_preview"]
    preserved = list(owner.glob(".oha-memory-conflict-*.md"))
    assert [path.read_bytes() for path in preserved] == ([second_save] if second_editor_save else [])
    assert not list(owner.glob(".oha-memory-*.tmp"))


def test_audit_compensation_preserves_later_editor_bytes(store):
    before = snapshot(store)
    owner = Path(before["disk_path"])
    profile = owner / "profile.md"
    changelog = owner / "changelog.md"
    previous_log = changelog.read_bytes()
    with pytest.raises(OSError, match="commit failed"):
        with memory_store.MemoryWriteTransaction() as transaction:
            store.upsert_memory_entry("owner", doc_type="profile", section="goals", fact="synthetic fact",
                                      expected_etag=before["etag"], transaction=transaction, today=TODAY)
            newer = profile.read_bytes() + b"\nnew editor content\n"
            editor_temp = owner / "editor-save.tmp"
            editor_temp.write_bytes(newer)
            editor_temp.replace(profile)
            raise OSError("commit failed")
    assert profile.read_bytes() == newer
    assert changelog.read_bytes() == previous_log
