#!/usr/bin/env python3
"""本地文档检查；不联网、不执行 Markdown 中的命令、不改写文件。"""
from __future__ import annotations

import argparse
import fnmatch
import json
import re
import subprocess
import unicodedata
from datetime import datetime
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

import yaml

ROOT = Path(__file__).resolve().parents[1]
KINDS = {'navigation', 'decision', 'contract', 'design', 'plan', 'runbook',
         'evidence', 'historical', 'template', 'mirror', 'runtime', 'reference', 'policy'}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def project_files(root):
    result = subprocess.run(['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard'],
                            cwd=root, check=True, capture_output=True)
    return sorted(set(result.stdout.decode().strip('\0').split('\0')) - {''})


def local_path(root, relative):
    path = (root / relative).resolve()
    require(path.is_relative_to(root.resolve()), f'路径越出仓库: {relative}')
    return path


def link_target(root, source, href):
    url = urlsplit(href)
    if url.scheme or url.netloc:
        return None
    path = unquote(url.path)
    relative = path.lstrip('/') if path.startswith('/') else str(source.parent / path) if path else str(source)
    return local_path(root, relative), unquote(url.fragment)


class Anchors(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = set()

    def handle_starttag(self, tag, attrs):
        self.ids.update(value for key, value in attrs if value and (key == 'id' or (tag == 'a' and key == 'name')))


def inline_text(token):
    return ''.join(child.content if child.type in {'text', 'code_inline', 'image'} else
                   ' ' if child.type in {'softbreak', 'hardbreak'} else ''
                   for child in (token.children or []))


def markdown(text):
    from markdown_it import MarkdownIt
    tokens = MarkdownIt('commonmark').enable('table').parse(text)
    anchors, used, links = set(), set(), []
    html = Anchors()
    for index, token in enumerate(tokens):
        if token.type == 'heading_open':
            title = inline_text(tokens[index + 1]).lower()
            slug = ''.join(c for c in title if c in '-_' or not unicodedata.category(c).startswith(('P', 'S', 'C')))
            slug = re.sub(r'\s', '-', slug)
            candidate, suffix = slug, 0
            while candidate in used:
                suffix += 1
                candidate = f'{slug}-{suffix}'
            used.add(candidate)
            anchors.add(candidate)
        if token.type == 'html_block':
            html.feed(token.content)
        for child in token.children or []:
            if child.type in {'link_open', 'image'}:
                href = child.attrGet('href' if child.type == 'link_open' else 'src')
                if href is not None:
                    links.append(href)
            elif child.type == 'html_inline':
                html.feed(child.content)
    return tokens, anchors | html.ids, links


def check_links(root, docs):
    parsed = {name: markdown((root / name).read_text()) for name in docs}
    count = 0
    for name, (_, _, links) in parsed.items():
        for href in links:
            target = link_target(root, Path(name), href)
            if target is None:
                continue
            path, anchor = target
            require(path.exists(), f'断链: {name} -> {href}')
            if anchor and path.suffix.lower() == '.md':
                key = path.relative_to(root.resolve()).as_posix()
                if key not in parsed:
                    # Targets outside the managed Markdown set are still checked.
                    anchors = markdown(path.read_text())[1]
                else:
                    anchors = parsed[key][1]
                require(anchor in anchors, f'缺少锚点: {name} -> {href}')
            count += 1
    return count


def read_catalog(root):
    data = yaml.safe_load((root / 'docs/catalog.yaml').read_text())
    require(isinstance(data, dict) and data.get('version') == 1, 'catalog version 必须为 1')
    return data


def check_mirrors(root, catalog, files):
    pairs = catalog.get('mirrors', [])
    sources, targets, relationships = set(), set(), {}
    for pair in pairs:
        source, target = pair['source'], pair['target']
        require(source not in sources and target not in targets, f'重复镜像: {source} -> {target}')
        sources.add(source); targets.add(target); relationships[target] = source
        a, b = local_path(root, source), local_path(root, target)
        require(a.is_file() and b.is_file(), f'镜像缺文件: {source} -> {target}')
        require(a.read_bytes() == b.read_bytes(), f'镜像不一致: {source} -> {target}')
    expected = set()
    for group in catalog.get('mirror_roots', []):
        a, b = group['source'], group['target']
        require(local_path(root, a).is_dir() and local_path(root, b).is_dir(), '镜像目录不存在')
        for name in files:
            for prefix, peer, reverse in [(a, b, False), (b, a, True)]:
                if name.startswith(prefix + '/'):
                    mapped = peer + name[len(prefix):]
                    expected.add((mapped, name) if reverse else (name, mapped))
    actual = {(pair['source'], pair['target']) for pair in pairs}
    require(expected == actual, f'镜像登记不完整/多余: {sorted(expected ^ actual)}')
    check_cycles(relationships)
    return len(pairs)


def check_cycles(edges):
    for start in edges:
        seen, node = set(), start
        while node in edges:
            require(node not in seen, f'来源关系循环: {start}')
            seen.add(node)
            node = edges[node]


def check_catalog(root, catalog, docs):
    declarations = catalog.get('documents', [])
    by_path = {}
    for item in declarations:
        name = item['path']
        require(name not in by_path, f'文档重复登记: {name}')
        require(name in docs, f'登记文档不存在或未受管: {name}')
        by_path[name] = item
    edges = {p['target']: p['source'] for p in catalog['mirrors']}
    for name in docs:
        matches = [by_path[name]] if name in by_path else [g for g in catalog.get('groups', []) if fnmatch.fnmatchcase(name, g['glob'])]
        require(len(matches) == 1, f'文档需唯一分类: {name} ({len(matches)} 个匹配)')
        item = matches[0]
        require(item.get('kind') in KINDS and isinstance(item.get('scope'), str) and item['scope'], f'分类无效: {name}')
        if item.get('source'):
            require(local_path(root, item['source']).is_file(), f'主来源不存在: {name}')
            edges[name] = item['source']
    for name in catalog.get('entrypoints', []):
        require(name in docs and (root / name).is_file(), f'入口不存在: {name}')
    for rule in catalog.get('impact_rules', []):
        for name in rule['review']:
            require(local_path(root, name).is_file(), f'影响提醒引用不存在: {name}')
    require(catalog.get('status') in docs, '状态入口不存在')
    check_cycles(edges)


def tables(tokens):
    rows, row, cell = None, None, None
    for token in tokens:
        if token.type == 'table_open':
            rows = []
        elif token.type == 'tr_open':
            row = []
        elif token.type in {'td_open', 'th_open'}:
            cell = {'text': '', 'links': []}
        elif rows is not None and cell is not None and token.type == 'inline':
            cell['text'] += inline_text(token)
            cell['links'].extend(c.attrGet('href') for c in token.children or [] if c.type == 'link_open')
        elif token.type in {'td_close', 'th_close'}:
            row.append(cell); cell = None
        elif token.type == 'tr_close':
            rows.append(row)
        elif token.type == 'table_close':
            yield rows
            rows = None


def check_evidence(root, path, package):
    text = path.read_text()
    match = re.match(r'\A---\n(.*?)\n---(?:\n|$)', text, flags=re.S)
    require(match is not None, f'完成证据缺少 front matter: {path.name}')
    data = yaml.safe_load(match.group(1))
    required = ['evidence_id', 'work_packages', 'checked_at', 'code_baseline', 'worktree_state',
                'environment', 'data_class', 'commands', 'result', 'limitations']
    require(isinstance(data, dict) and all(k in data for k in required), f'证据字段缺失: {path.name}')
    require(isinstance(data['work_packages'], list) and package in data['work_packages'], f'证据未覆盖 {package}')
    for key in ['evidence_id', 'checked_at', 'environment', 'data_class']:
        require(isinstance(data[key], str) and data[key].strip(), f'证据 {key} 无效: {path.name}')
    datetime.fromisoformat(data['checked_at'])
    require(isinstance(data['code_baseline'], str) and re.fullmatch(r'[0-9a-f]{40}', data['code_baseline']), '证据需完整 commit')
    require(data['worktree_state'] in {'clean', 'dirty'}, '证据 worktree_state 无效')
    require(data['result'] == 'PASS' and isinstance(data['limitations'], list), '完成证据需 PASS 及 limitations 列表')
    require(isinstance(data['commands'], list) and data['commands'], '完成证据缺少命令')
    for run in data['commands']:
        require(isinstance(run, dict) and isinstance(run.get('command'), str) and run['command'].strip()
                and run.get('result') == 'PASS' and type(run.get('exit_code')) is int and run['exit_code'] == 0,
                '完成证据命令需成功结果和退出码；未测/失败在 limitations 单列')
    if data['worktree_state'] == 'dirty':
        require(isinstance(data.get('change_manifest'), str), 'dirty 证据缺少 change_manifest')
        manifest = json.loads(local_path(root, data['change_manifest']).read_text())
        require(isinstance(manifest.get('files'), list) and manifest['files'], 'change_manifest 缺少文件摘要')
        paths = set()
        for item in manifest['files']:
            name = item['path']
            require(name not in paths, f'manifest 路径重复: {name}')
            local_path(root, name)
            paths.add(name)
            require(isinstance(item.get('sha256'), str) and re.fullmatch(r'[0-9a-f]{64}', item['sha256']), f'manifest hash 无效: {name}')
        # A historical manifest describes the tested snapshot, not every later checkout.
    return data


def check_status(root, catalog):
    source = Path(catalog['status'])
    expected_header = ['ID', '决策', '执行', '验证', '证据']
    matches = [t for t in tables(markdown((root / source).read_text())[0]) if t and [c['text'] for c in t[0]] == expected_header]
    require(len(matches) == 1, 'STATUS 必须有一张固定表头的工作包表')
    rows = matches[0][1:]
    require(rows, 'STATUS 工作包表不能为空')
    ids = set()
    for row in rows:
        require(len(row) == 5, '状态表列数错误')
        ident, decision, execution, verification, evidence = [c['text'].strip() for c in row]
        require(ident and ident not in ids, f'状态 ID 重复或为空: {ident}')
        ids.add(ident)
        require(decision in {'PROPOSED', 'ACCEPTED', 'SUPERSEDED_IN_SCOPE'}, f'{ident} 决策状态无效')
        require(execution in {'NOT_STARTED', 'IN_PROGRESS', 'BLOCKED', 'DONE'}, f'{ident} 执行状态无效')
        require(verification in {'NOT_RUN', 'PASS', 'FAIL', 'PARTIAL'}, f'{ident} 验证状态无效')
        if execution == 'NOT_STARTED':
            require(verification == 'NOT_RUN', f'{ident} 未开始不能声称已验证')
        if execution == 'BLOCKED':
            require(bool(evidence), f'{ident} 缺少阻断原因')
        if decision == 'SUPERSEDED_IN_SCOPE':
            require(bool(row[4]['links']), f'{ident} 缺少后继来源链接')
        if execution == 'DONE':
            require(decision in {'ACCEPTED', 'SUPERSEDED_IN_SCOPE'} and verification == 'PASS', f'{ident} 完成需已接受决策与 PASS')
            targets = [link_target(root, source, link) for link in row[4]['links']]
            require(targets and targets[0] is not None and targets[0][0].is_file(), f'{ident} 完成缺少本地证据')
            check_evidence(root, targets[0][0], ident)
    return len(rows)


def impact_notes(root, catalog):
    changed = subprocess.check_output(['git', 'diff', '--name-only', 'HEAD', '-z'], cwd=root).decode().split('\0')
    changed += subprocess.check_output(['git', 'ls-files', '--others', '--exclude-standard', '-z'], cwd=root).decode().split('\0')
    for rule in catalog.get('impact_rules', []):
        if any(fnmatch.fnmatchcase(name, pattern) for name in changed for pattern in rule['paths']):
            print('提示核对: ' + '、'.join(rule['review']))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--mirrors-only', action='store_true')
    parser.add_argument('--changed', action='store_true')
    args = parser.parse_args()
    try:
        files = project_files(ROOT)
        catalog = read_catalog(ROOT)
        mirrors = check_mirrors(ROOT, catalog, files)
        if args.mirrors_only:
            print(f'合同/fixture 镜像通过: {mirrors} 对')
            return
        docs = [name for name in files if name.lower().endswith('.md')]
        check_catalog(ROOT, catalog, docs)
        links = check_links(ROOT, docs)
        states = check_status(ROOT, catalog)
        print(f'文档检查通过: {len(docs)} 份 Markdown，{links} 个本地链接，{mirrors} 对镜像，{states} 个工作包')
        if args.changed:
            impact_notes(ROOT, catalog)
    except (ValueError, KeyError, TypeError, OSError, yaml.YAMLError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f'文档检查失败: {exc}\n')


if __name__ == '__main__':
    main()
