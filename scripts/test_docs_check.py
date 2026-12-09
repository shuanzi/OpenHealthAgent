"""文档门槛的有效反例：断链、错误状态、漂移、分类遗漏。"""
import json
import re

import pytest
import yaml

import docs_check as check


def write(root, name, text):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def test_links_parse_markdown_not_code(tmp_path):
    write(tmp_path, 'docs/a.md', '''# 开始
[引用][target]
[括号](<../a(b).md#hello-code>)
[中文](../目标.md#中文-标题)
![图](../image.svg)
[外部](https://example.invalid/no-network)
`[行内代码](missing.md)`
````markdown
```
[代码块](missing.md)
````
[target]: ../a(b).md#hello-code-1
''')
    write(tmp_path, 'a(b).md', '# Hello `code`\n# Hello code\n')
    write(tmp_path, '目标.md', '# 中文 标题\n')
    write(tmp_path, 'image.svg', '<svg/>')
    assert check.check_links(tmp_path, ['docs/a.md', 'a(b).md', '目标.md']) == 4


def test_duplicate_heading_collisions_and_explicit_anchors(tmp_path):
    write(tmp_path, 'a.md', '''# Repeat
# Repeat
# Repeat-1
<a id="custom"></a><a name=legacy></a>
[二](#repeat-1) [冲突](#repeat-1-1) [显式](#custom) [旧](#legacy)
''')
    assert check.check_links(tmp_path, ['a.md']) == 4


@pytest.mark.parametrize('target', ['missing.md', 'a.md#missing', '../escape.md'])
def test_bad_links_fail(tmp_path, target):
    write(tmp_path, 'a.md', f'# Title\n[坏链接]({target})\n')
    with pytest.raises(ValueError):
        check.check_links(tmp_path, ['a.md'])


def test_encoded_path_and_root_relative_link(tmp_path):
    write(tmp_path, 'a.md', '[空格](/docs/with%20space.md#title)')
    write(tmp_path, 'docs/with space.md', '# Title')
    assert check.check_links(tmp_path, ['a.md']) == 1


def mirror_catalog(root):
    write(root, 'contracts/test.md', '# 合同')
    write(root, 'mvp_task_package/contracts/test.md', '# 合同')
    return {'mirror_roots': [{'source': 'contracts', 'target': 'mvp_task_package/contracts'}],
            'mirrors': [{'source': 'contracts/test.md', 'target': 'mvp_task_package/contracts/test.md'}]}


def test_mirror_drift_fails(tmp_path):
    catalog = mirror_catalog(tmp_path)
    files = ['contracts/test.md', 'mvp_task_package/contracts/test.md']
    assert check.check_mirrors(tmp_path, catalog, files) == 1
    write(tmp_path, files[1], 'changed')
    with pytest.raises(ValueError, match='镜像不一致'):
        check.check_mirrors(tmp_path, catalog, files)


@pytest.mark.parametrize('extra', ['contracts/new.sql', 'mvp_task_package/contracts/new.sql'])
def test_new_unregistered_mirror_fails(tmp_path, extra):
    catalog = mirror_catalog(tmp_path)
    write(tmp_path, extra, 'schema')
    with pytest.raises(ValueError, match='登记不完整'):
        check.check_mirrors(tmp_path, catalog, ['contracts/test.md', 'mvp_task_package/contracts/test.md', extra])


def test_duplicate_mirror_fails(tmp_path):
    catalog = mirror_catalog(tmp_path)
    catalog['mirrors'] *= 2
    with pytest.raises(ValueError, match='重复镜像'):
        check.check_mirrors(tmp_path, catalog, [])


def doc_catalog(root):
    write(root, 'a.md', '# A')
    write(root, 'b.md', '# B')
    return {'status': 'a.md', 'entrypoints': ['a.md'], 'mirrors': [], 'groups': [],
            'documents': [{'path': p, 'kind': 'reference', 'scope': 'test'} for p in ['a.md', 'b.md']]}


def test_classification_coverage(tmp_path):
    catalog = doc_catalog(tmp_path)
    check.check_catalog(tmp_path, catalog, ['a.md', 'b.md'])
    write(tmp_path, 'new.md', '# New')
    with pytest.raises(ValueError, match='唯一分类'):
        check.check_catalog(tmp_path, catalog, ['a.md', 'b.md', 'new.md'])


def test_ambiguous_groups_fail(tmp_path):
    catalog = doc_catalog(tmp_path)
    catalog['documents'] = []
    catalog['groups'] = [{'glob': '*.md', 'kind': 'reference', 'scope': 'test'}] * 2
    with pytest.raises(ValueError, match='唯一分类'):
        check.check_catalog(tmp_path, catalog, ['a.md', 'b.md'])


def test_canonical_cycle_fails(tmp_path):
    catalog = doc_catalog(tmp_path)
    catalog['documents'][0]['source'] = 'b.md'
    catalog['documents'][1]['source'] = 'a.md'
    with pytest.raises(ValueError, match='来源关系循环'):
        check.check_catalog(tmp_path, catalog, ['a.md', 'b.md'])


def test_missing_entrypoint_fails(tmp_path):
    catalog = doc_catalog(tmp_path)
    catalog['entrypoints'] = ['missing.md']
    with pytest.raises(ValueError, match='入口不存在'):
        check.check_catalog(tmp_path, catalog, ['a.md', 'b.md'])


def status(root, decision='ACCEPTED', execution='DONE', verification='PASS', evidence='[报告](report.md)'):
    write(root, 'docs/STATUS.md', f'''# 状态
| ID | 决策 | 执行 | 验证 | 证据 |
| --- | --- | --- | --- | --- |
| D2 | {decision} | {execution} | {verification} | {evidence} |
''')
    return {'status': 'docs/STATUS.md'}


def evidence(root, **overrides):
    write(root, 'scripts/example.py', '# test-only fixture')
    write(root, 'docs/changes.json', json.dumps({'files': [{'path': 'scripts/example.py', 'sha256': 'a' * 64}]}))
    data = dict(evidence_id='fixture', work_packages=['D2'], checked_at='2026-11-04T12:00:00+08:00',
                code_baseline='a' * 40, worktree_state='dirty', environment='pytest temporary fixture',
                data_class='synthetic', commands=[{'command': 'fixture check', 'result': 'PASS', 'exit_code': 0}],
                result='PASS', limitations=['仅用于检查器测试'], change_manifest='docs/changes.json')
    data.update(overrides)
    write(root, 'docs/report.md', '---\n' + yaml.safe_dump(data, allow_unicode=True) + '---\n# 测试用报告\n')
    return data


def test_done_needs_actual_evidence_file(tmp_path):
    catalog = status(tmp_path)
    with pytest.raises(ValueError, match='完成缺少本地证据'):
        check.check_status(tmp_path, catalog)
    evidence(tmp_path)
    assert check.check_status(tmp_path, catalog) == 1


def test_plain_text_report_cannot_prove_done(tmp_path):
    catalog = status(tmp_path)
    write(tmp_path, 'docs/report.md', '# 报告\n通过')
    with pytest.raises(ValueError, match='front matter'):
        check.check_status(tmp_path, catalog)


@pytest.mark.parametrize('overrides', [
    {'work_packages': ['RW0']}, {'commands': []}, {'result': 'PARTIAL'},
    {'code_baseline': 'unknown'}, {'worktree_state': 'dirty', 'change_manifest': None},
    {'commands': [{'command': 'test', 'result': 'PASS', 'exit_code': 1}]},
    {'checked_at': 'not-a-date'}, {'limitations': None},
])
def test_invalid_completion_evidence_fails(tmp_path, overrides):
    catalog = status(tmp_path)
    evidence(tmp_path, **overrides)
    with pytest.raises(ValueError):
        check.check_status(tmp_path, catalog)


@pytest.mark.parametrize('kwargs', [
    {'decision': 'UNKNOWN'}, {'execution': 'COMPLETE'}, {'verification': 'SKIPPED'},
    {'execution': 'NOT_STARTED', 'verification': 'PASS'},
    {'execution': 'DONE', 'verification': 'PARTIAL'},
    {'decision': 'PROPOSED', 'execution': 'DONE'},
    {'decision': 'SUPERSEDED_IN_SCOPE', 'execution': 'NOT_STARTED', 'verification': 'NOT_RUN', 'evidence': '没有后继链接'},
    {'execution': 'BLOCKED', 'verification': 'NOT_RUN', 'evidence': ''},
])
def test_invalid_states_fail(tmp_path, kwargs):
    catalog = status(tmp_path, **kwargs)
    evidence(tmp_path)
    with pytest.raises(ValueError):
        check.check_status(tmp_path, catalog)


def test_planned_package_does_not_require_fake_evidence(tmp_path):
    catalog = status(tmp_path, execution='NOT_STARTED', verification='NOT_RUN', evidence='等待用户恢复实施确认')
    assert check.check_status(tmp_path, catalog) == 1


PRIVATE_EVIDENCE_PATHS = [
    '/Users/alice/foo', '/home/bob/x', '/tmp/run.log', '/private/tmp/a',
    '/private/var/folders/xx', '.gemini/antigravity', 'scratch/report.md',
]
NEW_EVIDENCE_DATES = ['"2026-12-09"', '2026-12-09', '2026-12-10T00:15:00+08:00']


def evidence_catalog():
    return {'documents': [], 'groups': [{'glob': 'docs/*.md', 'kind': 'evidence', 'scope': 'test'}]}


@pytest.mark.parametrize('private_path', PRIVATE_EVIDENCE_PATHS)
@pytest.mark.parametrize('checked_at', NEW_EVIDENCE_DATES)
@pytest.mark.parametrize('location', ['body', 'commands'])
def test_new_evidence_rejects_personal_and_volatile_paths(tmp_path, private_path, checked_at, location):
    header = f'---\nchecked_at: {checked_at}\n'
    if location == 'commands':
        text = header + f'commands:\n- command: cat {private_path}\n---\n# 报告\n'
        lineno = 4
    else:
        text = header + f'---\n# 报告\n证据位置：{private_path}\n'
        lineno = 5
    name = 'docs/new.md'
    write(tmp_path, name, text)
    with pytest.raises(ValueError, match=re.escape(f'证据包含个人或易失本机路径: {name}:{lineno} (')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('private_path', PRIVATE_EVIDENCE_PATHS)
@pytest.mark.parametrize('header', ['', '---\nkind: evidence\n---\n',
                                    '---\nchecked_at: invalid-date\n---\n',
                                    '---\nchecked_at: 20261208\n---\n'])
def test_evidence_without_valid_cutoff_date_is_scanned(tmp_path, private_path, header):
    name = 'docs/new.md'
    write(tmp_path, name, header + private_path + '\n')
    catalog = {'documents': [{'path': name, 'kind': 'evidence', 'scope': 'test'}], 'groups': []}
    lineno = header.count('\n') + 1
    with pytest.raises(ValueError, match=re.escape(f'{name}:{lineno} (')):
        check.check_evidence_paths(tmp_path, catalog, [name])


@pytest.mark.parametrize('private_path', PRIVATE_EVIDENCE_PATHS)
def test_new_evidence_checks_referenced_change_manifest(tmp_path, private_path):
    name, manifest = 'docs/new.md', 'docs/changes.json'
    write(tmp_path, name, f'---\nchecked_at: "2026-12-09"\nchange_manifest: {manifest}\n---\n# 报告\n')
    write(tmp_path, manifest, json.dumps({'files': [{'path': private_path}]}, indent=2))
    with pytest.raises(ValueError, match=re.escape(f'证据包含个人或易失本机路径: {manifest}:4 (')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('checked_at', ['"2026-12-08"', '2026-12-08', '2026-12-08T23:59:59-12:00'])
def test_frozen_historical_evidence_and_manifest_are_exempt(tmp_path, checked_at):
    name, manifest = 'docs/old.md', 'docs/old.json'
    write(tmp_path, name, f'---\nchecked_at: {checked_at}\nchange_manifest: {manifest}\n---\n' + '\n'.join(PRIVATE_EVIDENCE_PATHS))
    write(tmp_path, manifest, json.dumps({'path': '/Users/alice/old'}))
    check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('checked_at', NEW_EVIDENCE_DATES)
def test_clean_new_evidence_and_manifest_use_portable_paths(tmp_path, checked_at):
    name, manifest = 'docs/clean.md', 'docs/clean.json'
    write(tmp_path, name, f'---\nchecked_at: {checked_at}\nchange_manifest: {manifest}\n'
          'commands:\n- command: $VENV_PY scripts/docs_check.py\n---\n'
          '工作区：<worktree>；日志：<evidence-dir>/run.log\n'
          '仓库路径：deployment/railway/tmp/config；HTTPS：https://example.invalid/tmp/help\n')
    write(tmp_path, manifest, json.dumps({'files': [{'path': 'scripts/docs_check.py'}]}))
    check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


def test_evidence_hygiene_uses_catalog_override_and_ignores_other_kinds(tmp_path):
    name = 'docs/reference.md'
    write(tmp_path, name, '/Users/alice/reference\n')
    catalog = evidence_catalog()
    catalog['documents'] = [{'path': name, 'kind': 'reference', 'scope': 'test'}]
    check.check_evidence_paths(tmp_path, catalog, [name])


def test_duplicate_checked_at_cannot_grant_historical_exemption(tmp_path):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\nchecked_at: "2026-11-01"\n---\n/Users/alice/x\n')
    with pytest.raises(ValueError, match='front matter 存在重复键: checked_at'):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('header', [
    'checked_at: 2026-02-30', 'checked_at: 2026-13-45', 'checked_at: [broken',
])
@pytest.mark.parametrize('location', ['body', 'manifest'])
def test_broken_yaml_does_not_bypass_raw_evidence_or_manifest_scan(tmp_path, header, location):
    name, manifest = 'docs/new.md', 'docs/changes.json'
    body = '/home/bob/x' if location == 'body' else '# 报告'
    write(tmp_path, name, f'---\n{header}\nchange_manifest: "{manifest}"\n---\n{body}\n')
    write(tmp_path, manifest, '{"path":"/Users/alice/x"}')
    target = f'{name}:5' if location == 'body' else f'{manifest}:1'
    with pytest.raises(ValueError, match=re.escape(target)):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('newline', ['\n', '\r\n'])
def test_front_matter_delimiters_allow_trailing_whitespace_and_scan_manifest(tmp_path, newline):
    name, manifest = 'docs/new.md', 'docs/changes.json'
    text = f'--- \t\nchecked_at: "2026-12-09"\nchange_manifest: {manifest}\n---   \n# 报告\n'
    write(tmp_path, name, text.replace('\n', newline))
    write(tmp_path, manifest, '{"path":"/tmp/run.log"}')
    with pytest.raises(ValueError, match=re.escape(f'{manifest}:1')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


def test_completion_evidence_uses_shared_front_matter_delimiters(tmp_path):
    evidence(tmp_path)
    path = tmp_path / 'docs/report.md'
    path.write_text(path.read_text().replace('---\n', '---   \n'))
    assert check.check_evidence(tmp_path, path, 'D2')['evidence_id'] == 'fixture'


@pytest.mark.parametrize('encoded', [r'\/Users\/alice\/x', r'\x2fUsers\x2falice', r'\u002fUsers\u002falice'])
@pytest.mark.parametrize('as_key', [False, True])
def test_yaml_decoded_strings_and_keys_cannot_hide_personal_paths(tmp_path, encoded, as_key):
    name = 'docs/new.md'
    field = f'"{encoded}": clean' if as_key else f'commands:\n- command: "{encoded}"'
    write(tmp_path, name, f'---\nchecked_at: "2026-12-09"\n{field}\n---\n# 报告\n')
    with pytest.raises(ValueError, match='证据包含个人或易失本机路径: docs/new.md:.*Users'):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('front_matter', [r'"\/Users\/alice\/x"', r'- "\/Users\/alice\/x"'])
def test_non_mapping_yaml_front_matter_still_scans_decoded_strings(tmp_path, front_matter):
    name = 'docs/new.md'
    write(tmp_path, name, f'---\n{front_matter}\n---\n# 报告\n')
    with pytest.raises(ValueError, match='证据包含个人或易失本机路径: docs/new.md:.*Users'):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('encoded', [r'\/Users\/alice\/x', r'\u002fUsers\u002falice'])
@pytest.mark.parametrize('as_key', [False, True])
def test_json_decoded_strings_and_keys_cannot_hide_personal_paths(tmp_path, encoded, as_key):
    name, manifest = 'docs/new.md', 'docs/changes.json'
    write(tmp_path, name, f'---\nchecked_at: "2026-12-09"\nchange_manifest: {manifest}\n---\n# 报告\n')
    text = '{"' + encoded + '":"clean"}' if as_key else '{"files":[{"path":"' + encoded + '"}]}'
    write(tmp_path, manifest, text)
    with pytest.raises(ValueError, match='证据包含个人或易失本机路径: docs/changes.json:.*Users'):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('candidate', [
    'https://example.com/home/guide', 'https://example.com/tmp/page',
    'http://example.com/Users/alice', 'https://example.com/private/var/folders/x',
    'https://example.com/foo/.gemini/x', 'docs/scratch/example.md',
    'packages/foo/scratch/bar.md', 'foo/home/bar', 'docs/tmp/a',
])
def test_remote_urls_and_repository_relative_paths_do_not_trigger_hygiene(tmp_path, candidate):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\n---\n' + candidate + '\n')
    check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('candidate', [
    'file:///Users/alice/foo', 'file:///home/bob/x', 'file:///tmp/run.log',
    'scratch/report.md', '/scratch/report.md', 'foo/.gemini/x', '/path/.gemini/x',
    '/var/folders/xx', 'output=/Users/alice/x', 'PATH=/a:/home/bob/x',
])
def test_local_file_urls_and_personal_path_boundaries_remain_forbidden(tmp_path, candidate):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\n---\n' + candidate + '\n')
    with pytest.raises(ValueError, match=re.escape(f'{name}:4')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('date_text', ['2026-02-30', '2026-13-45'])
@pytest.mark.parametrize('reference', [
    '"docs/manifest with spaces.json"', "'docs/manifest with spaces.json'",
    '>\n  docs/manifest with spaces.json', '|\n  docs/manifest with spaces.json',
])
def test_invalid_yaml_date_preserves_complete_manifest_reference(tmp_path, date_text, reference):
    name, manifest = 'docs/new.md', 'docs/manifest with spaces.json'
    write(tmp_path, name, f'---\nchecked_at: {date_text}\nchange_manifest: {reference}\n---\n# 报告\n')
    write(tmp_path, manifest, r'{"path":"\/Users\/alice\/secret"}')
    with pytest.raises(ValueError, match=re.escape(f'{manifest}:')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('date_text', ['2026-02-30', '2026-13-45'])
def test_invalid_yaml_date_preserves_decoded_other_fields(tmp_path, date_text):
    name = 'docs/new.md'
    write(tmp_path, name, f'---\nchecked_at: {date_text}\ncommands:\n- command: "\\x2fUsers\\x2falice\\x2fsecret"\n---\n# 报告\n')
    with pytest.raises(ValueError, match='证据包含个人或易失本机路径: docs/new.md:.*Users'):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('reference', ['"docs/manifest with spaces.json"', "'docs/manifest with spaces.json'"])
def test_broken_yaml_fallback_preserves_quoted_manifest_spaces(tmp_path, reference):
    name, manifest = 'docs/new.md', 'docs/manifest with spaces.json'
    write(tmp_path, name, f'---\nchecked_at: [broken\nchange_manifest: {reference}\n---\n# 报告\n')
    write(tmp_path, manifest, r'{"path":"\/Users\/alice\/secret"}')
    with pytest.raises(ValueError, match=re.escape(f'{manifest}:')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('encoded', [r'\/Users\/alice\/secret', r'\u002fUsers\u002falice\u002fsecret'])
def test_manifest_duplicate_members_cannot_overwrite_encoded_private_path(tmp_path, encoded):
    name, manifest = 'docs/new.md', 'docs/changes.json'
    write(tmp_path, name, f'---\nchecked_at: "2026-12-09"\nchange_manifest: {manifest}\n---\n# 报告\n')
    write(tmp_path, manifest, '{"a":"' + encoded + '","a":"safe"}')
    with pytest.raises(ValueError, match=re.escape(f'{manifest}:')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('candidate', [
    'file://localhost/Users/alice/foo', 'file://127.0.0.1/home/bob/x',
    'file://my-mac.local/tmp/run.log', 'file://[::1]/Users/alice/foo',
    'FILE://LOCALHOST/Users/alice/foo', 'FILE://[::1]/tmp/run.log',
])
def test_file_uri_authority_does_not_hide_local_personal_paths(tmp_path, candidate):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\n---\n' + candidate + '\n')
    with pytest.raises(ValueError, match=re.escape(f'{name}:4')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('candidate', [
    'https://[::1]/a/.gemini/b',
    '[doc](https://[2001:db8::1]:8443/home/guide)',
    'HTTPS://[2001:DB8::1]:8443/tmp/run.log',
    'HTTP://example.com/a/.gemini/b',
])
def test_ipv6_and_uppercase_remote_urls_are_stripped_completely(tmp_path, candidate):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\n---\n' + candidate + '\n')
    check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


def test_duplicate_private_yaml_key_error_redacts_decoded_key(tmp_path):
    name = 'docs/new.md'
    encoded = r'\/Users\/alice\/secret'
    write(tmp_path, name, f'---\nchecked_at: "2026-12-09"\n"{encoded}": first\n"{encoded}": second\n---\n# 报告\n')
    with pytest.raises(ValueError, match='front matter 存在重复键') as error:
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])
    assert '/Users/alice/secret' not in str(error.value)
    assert 'alice' not in str(error.value)


def test_structured_locations_never_embed_arbitrary_dictionary_keys():
    private_key = 'private note for alice'
    entries = list(check.iter_structured_strings({private_key: {'command': '/Users/alice/secret'}}))
    assert all(private_key not in location for location, _ in entries)
    assert any('<key>' in location and value == '/Users/alice/secret' for location, value in entries)


def test_cli_duplicate_key_failure_does_not_echo_decoded_personal_path(tmp_path, monkeypatch, capsys):
    status(tmp_path, execution='NOT_STARTED', verification='NOT_RUN', evidence='等待')
    name = 'docs/new.md'
    encoded = r'\/Users\/alice\/secret'
    write(tmp_path, name, f'---\n"{encoded}": first\n"{encoded}": second\n---\n# 报告\n')
    catalog = dict(version=1, status='docs/STATUS.md', mirrors=[], groups=[],
                   documents=[dict(path='docs/STATUS.md', kind='reference', scope='test'),
                              dict(path=name, kind='evidence', scope='test')])
    write(tmp_path, 'docs/catalog.yaml', yaml.safe_dump(catalog))
    monkeypatch.setattr(check, 'ROOT', tmp_path)
    monkeypatch.setattr(check, 'project_files', lambda root: ['docs/STATUS.md', name])
    monkeypatch.setattr('sys.argv', ['docs_check.py'])
    with pytest.raises(SystemExit) as error:
        check.main()
    assert error.value.code == 1
    stderr = capsys.readouterr().err
    assert 'front matter 存在重复键' in stderr
    assert 'alice' not in stderr and '/Users/alice/secret' not in stderr


def test_path_loader_preserves_timestamp_text_without_changing_completion_loader():
    text = 'checked_at: 2026-02-30\ncommands: ["safe"]\n'
    data = yaml.load(text, Loader=check.EvidencePathFrontMatterLoader)
    assert data == {'checked_at': '2026-02-30', 'commands': ['safe']}
    with pytest.raises(ValueError):
        yaml.load(text, Loader=check.UniqueKeySafeLoader)


def test_decoded_value_error_redacts_unsafe_parent_key(tmp_path):
    name = 'docs/new.md'
    write(tmp_path, name, '---\nchecked_at: "2026-12-09"\n"private note for alice":\n'
          '  command: "\\/Users\\/bob\\/secret"\n---\n# 报告\n')
    with pytest.raises(ValueError) as error:
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])
    message = str(error.value)
    assert '证据包含个人或易失本机路径' in message and '[<key>].command' in message
    assert 'alice' not in message and '/Users/bob/secret' not in message


def test_unhashable_yaml_key_error_does_not_echo_source_line():
    text = '? ["\\/Users\\/alice\\/secret"]\n: value\n'
    with pytest.raises(yaml.YAMLError) as error:
        yaml.load(text, Loader=check.UniqueKeySafeLoader)
    assert '键不可哈希' in str(error.value)
    assert 'alice' not in str(error.value) and '/Users/alice/secret' not in str(error.value)


@pytest.mark.parametrize('timestamp', ['2026-12-8t1:00:00Z', '2026-12-08 01:02:03 -5'])
def test_yaml11_historical_timestamps_retain_exemption(tmp_path, timestamp):
    name = 'docs/old.md'
    write(tmp_path, name, f'---\nchecked_at: {timestamp}\n---\n/Users/alice/legacy.log\n')
    check.check_evidence_paths(tmp_path, evidence_catalog(), [name])


@pytest.mark.parametrize('timestamp', ['2026-12-9t1:00:00Z', '2026-12-09 01:02:03 -5'])
def test_yaml11_new_timestamps_are_still_scanned(tmp_path, timestamp):
    name = 'docs/new.md'
    write(tmp_path, name, f'---\nchecked_at: {timestamp}\n---\n/Users/alice/secret.log\n')
    with pytest.raises(ValueError, match=re.escape(f'{name}:4')):
        check.check_evidence_paths(tmp_path, evidence_catalog(), [name])
