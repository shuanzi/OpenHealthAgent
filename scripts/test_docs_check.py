"""文档门槛的有效反例：断链、错误状态、漂移、分类遗漏。"""
import json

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
