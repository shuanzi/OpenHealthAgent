"""Stateless JSON-RPC tool transport for Personal Agent."""

from dataclasses import dataclass
import json

from .family_schema import P0_CORE_METRIC_TYPES, P1_METRIC_UNITS
from .mac_desktop_read import DISCLAIMER, METRIC_MAP
from .mac_family_admin import EXPERIMENT_STATUSES


VERSIONS = ('2025-11-25', '2025-03-26', '2024-11-05')
DATE = {'type': 'string', 'format': 'date'}
INSTANT = {'type': 'string', 'format': 'date-time', 'pattern': r'(?:[Zz]|\+00:00)$'}
CORE_METRICS = tuple(metric for metric in METRIC_MAP if metric in P0_CORE_METRIC_TYPES)
METRIC = {'type': 'string', 'enum': [*CORE_METRICS, *P1_METRIC_UNITS]}
KINDS = {'type': 'string', 'enum': ['daily_brief', 'monitoring_record']}
DATES = {'from': DATE, 'to': DATE}


def bounded_limit(default, maximum):
    return {'type': 'integer', 'minimum': 1, 'maximum': maximum, 'default': default}


PAGE = {'cursor': {'type': 'string', 'minLength': 1, 'maxLength': 2048}, 'limit': bounded_limit(30, 100)}
STRING = {'type': 'string'}
ENTRY_ID = {'type': 'string', 'pattern': r'^mem_[0-9]{8}_[0-9]{2,}$'}
ETAG = {'type': 'string', 'pattern': r'^[0-9a-f]{64}$'}
TAG_KEY = {'type': 'string', 'pattern': r'^[a-z][a-z0-9_-]{0,63}$'}
EXPERIMENT_STATUS = {'type': 'string', 'enum': list(EXPERIMENT_STATUSES)}
DOC_TYPE = {'type': 'string', 'enum': ['profile', 'active_context']}
MEMORY_STATUS = {'type': 'string', 'enum': ['confirmed', 'proposed']}
RESOLUTION = {'type': 'string', 'enum': ['accept', 'dismiss']}


@dataclass(frozen=True)
class Tool:
    name: str
    path: str
    scope: str
    description: str
    properties: dict
    required: tuple = ()
    method: str = 'GET'

    def definition(self):
        schema = dict(type='object', properties=self.properties, additionalProperties=False)
        if self.required:
            schema['required'] = list(self.required)
        return dict(name=self.name, description=f'{self.description}。{DISCLAIMER}', inputSchema=schema,
                    annotations={'readOnlyHint': self.method == 'GET', 'idempotentHint': True})


TOOLS = (
    Tool('get_member_profile', 'profile', 'read:l1', '查询已授权成员资料及权限', {}),
    Tool('get_sync_freshness', 'freshness', 'read:l1', '查询最近可靠入库时间与有效事实归属日', {}),
    Tool('get_daily_brief_context', 'brief-context', 'read:l1', '查询当日、前一天和 7／28 日基线', {'date': DATE}),
    Tool('get_metric_trend', 'trends', 'read:l1', '按日或 ISO 周查询已授权指标趋势',
         {'metric_type': METRIC, **DATES, 'limit': bounded_limit(30, 365),
          'grain': {'type': 'string', 'enum': ['day', 'week'], 'default': 'day'}}, ('metric_type',)),
    Tool('get_sleep_details', 'sleep', 'read:l2', '查询有效睡眠分期与汇总', {'date': DATE}),
    Tool('list_workouts', 'workouts', 'read:l2', '分页查询有效训练摘要',
         {**DATES, **PAGE, 'workout_type': {'type': 'string', 'minLength': 1, 'maxLength': 80}}),
    Tool('get_metric_samples', 'samples', 'read:l3', '查询 UTC 半开区间内的有效样本，窗口最多 24 小时',
         {'metric_type': METRIC, 'start': INSTANT, 'end': INSTANT, 'limit': bounded_limit(50, 200)},
         ('metric_type', 'start', 'end')),
    Tool('write_member_record', 'records', 'records:write', '创建或更新该成员的 Agent 归档',
         {'record_type': KINDS, 'local_date': DATE,
          'record_key': {'type': 'string', 'pattern': r'^[A-Za-z0-9_.-]{1,64}$', 'default': 'default'},
          'title': {'type': 'string', 'description': '去除首尾空白后 1–160 字符'},
          'summary_markdown': {'type': 'string', 'maxLength': 16384, 'description': '最多 16384 UTF-8 字节'},
          'payload_json': {'type': 'object', 'default': {}, 'description': 'JCS 编码后最多 32768 字节'},
          'model_label': {'type': ['string', 'null'], 'maxLength': 120}},
         ('record_type', 'local_date', 'title', 'summary_markdown'), 'POST'),
    Tool('list_member_records', 'records', 'records:read', '分页列举该成员的 Agent 归档',
         {'record_type': KINDS, **DATES, **PAGE}),
    Tool('get_longevity_summary', 'longevity', 'read:l1', '查看长寿轨迹、速度和改进杠杆', {'date': DATE}),
    Tool('get_member_memory', 'memory', 'memory:read', '读取个人画像、活跃上下文与复合 etag',
         {'include_expired': {'type': 'boolean', 'default': False}}),
    Tool('upsert_memory_entry', 'memory/entries', 'memory:write', '按 etag 增量写入一条记忆',
         {'doc_type': DOC_TYPE, 'section': STRING, 'entry_id': ENTRY_ID,
          'fact': {'type': 'string', 'minLength': 1, 'maxLength': 160}, 'valid_from': DATE,
          'expires_at': {'type': 'string', 'description': 'YYYY-MM-DD，长期画像可用「长期」'},
          'status': MEMORY_STATUS, 'expected_etag': ETAG}, ('doc_type', 'section', 'fact', 'expected_etag'), 'POST'),
    Tool('archive_memory_entry', 'memory/entries/{entry_id}/archive', 'memory:write', '按 etag 归档一条记忆',
         {'entry_id': ENTRY_ID, 'reason': STRING, 'expected_etag': ETAG}, ('entry_id', 'expected_etag'), 'POST'),
    Tool('compact_member_memory', 'memory/compact', 'memory:write', '整理过期的活跃记忆',
         {'expected_etag': ETAG}, method='POST'),
    Tool('resolve_memory_proposal', 'memory/proposals/{entry_id}/resolve', 'memory:write', '按机主明确指令采纳或忽略提议',
         {'entry_id': ENTRY_ID, 'action': RESOLUTION, 'target_section': STRING, 'expected_etag': ETAG},
         ('entry_id', 'action', 'expected_etag'), 'POST'),
    Tool('list_experiments', 'experiments', 'read:l1', '查看实验定义及分组样本进度', {'status': EXPERIMENT_STATUS}),
    Tool('log_behavior', 'behavior-logs', 'records:write', '幂等记录对话明确的是或否行为',
         {'local_date': DATE, 'tag_key': TAG_KEY, 'occurred': {'type': 'boolean'}, 'value_text': STRING,
          'logged_time_local': STRING, 'source': {'type': 'string', 'enum': ['agent_chat']}},
         ('local_date', 'tag_key', 'occurred'), 'POST'),
    Tool('get_experiment_impacts', 'experiments/impacts', 'read:l1', '查看实验影响或达到 5/5 所需的分组进度',
         {'experiment_id': STRING, 'date': DATE}),
    Tool('get_weekly_review_context', 'weekly-review-context', 'read:l1', '查询周复盘、个人基线与长期坚持趋势',
         {'week_id': {'type': 'string', 'description': '可选 ISO 周（YYYY-Www），默认仓库时区今日之前的上个完整 ISO 周'}}),
)
BY_NAME = {tool.name: tool for tool in TOOLS}
BY_ROUTE = {(tool.method, tool.path): tool for tool in TOOLS}
ROUTES = {tool.path for tool in TOOLS} | {'mcp'}


def rpc_error(identifier, code, message):
    return dict(jsonrpc='2.0', id=identifier, error=dict(code=code, message=message))


def rpc_result(identifier, result):
    return dict(jsonrpc='2.0', id=identifier, result=result)


def tool_result(projection, *, is_error=False):
    compact = json.dumps(projection, ensure_ascii=False, separators=(',', ':'), allow_nan=False)
    result = dict(content=[dict(type='text', text=compact)], isError=is_error)
    if not is_error:
        result['structuredContent'] = projection
    return result


def handle_mcp(body, version_headers, call):
    """Return business outcome, safe audit label, and transport response."""
    identifier = body.get('id')
    method = body.get('method')
    if (body.get('jsonrpc') != '2.0' or not isinstance(method, str)
            or ('id' in body and type(identifier) not in (str, int))
            or set(body) - {'jsonrpc', 'method', 'id', 'params'}):
        return 400, 'mcp', rpc_error(None, -32600, 'Invalid Request')
    if version_headers and (len(version_headers) != 1 or version_headers[0] not in {v.encode() for v in VERSIONS}):
        return 400, 'mcp', rpc_error(identifier, -32600, 'Unsupported protocol version')

    params = body.get('params', {})
    if 'id' not in body:
        if method == 'notifications/initialized' and params == {}:
            return 202, 'mcp', None
        if method == 'notifications/cancelled' and isinstance(params, dict):
            return 202, 'mcp', None
        return 400, 'mcp', rpc_error(None, -32600, 'Invalid notification')

    if not isinstance(params, dict):
        return 400, 'mcp', rpc_error(identifier, -32602, 'Invalid params')
    if method == 'initialize':
        version = params.get('protocolVersion')
        if not isinstance(version, str) or set(params) - {'protocolVersion', 'clientInfo', 'capabilities', '_meta'}:
            return 400, 'mcp', rpc_error(identifier, -32602, 'Invalid params')
        result = dict(protocolVersion=version if version in VERSIONS else VERSIONS[0],
                      capabilities={'tools': {}}, serverInfo={'name': 'openhealth-agent', 'version': '1.0.0'})
    elif method == 'ping' and set(params) <= {'_meta'}:
        result = {}
    elif method == 'tools/list' and set(params) <= {'_meta'}:
        result = {'tools': [tool.definition() for tool in TOOLS]}
    elif method == 'tools/call':
        name = params.get('name')
        tool = BY_NAME.get(name) if isinstance(name, str) else None
        if tool is None or set(params) - {'name', 'arguments', '_meta'}:
            return 400, tool.name if tool else 'mcp', rpc_error(identifier, -32602, 'Invalid tool parameters')
        outcome, projection = call(tool, params.get('arguments', {}))
        result = tool_result(projection, is_error=outcome >= 400)
        return outcome, tool.name, rpc_result(identifier, result)
    elif method in ('ping', 'tools/list'):
        return 400, 'mcp', rpc_error(identifier, -32602, 'Invalid params')
    else:
        return 404, 'mcp', rpc_error(identifier, -32601, 'Method not found')
    return 200, 'mcp', rpc_result(identifier, result)
