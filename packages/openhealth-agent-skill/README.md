# OpenHealth Personal Agent 接入

此包将单成员 Token 接到 OpenHealthAgent 家庭仓库。CLI、MCP HTTP 和 MCP stdio 共用 `/agent/v1` 的授权与审计。安装 Python 3.9 或更新版本，把本目录的 `bin` 加入 `PATH`，也可使用 [openhealth-cli](bin/openhealth-cli) 的绝对路径。CLI 仅使用 Python 标准库。

## 连接与凭据

在机主工作台为目标成员签发 Agent Token，按需开放指标及作用域。将凭据安全注入 `OPENHEALTH_AGENT_TOKEN`，或把单行原始 Token 保存为当前用户拥有的普通文件，权限设为 `0600`，通过 `--token-file` 指定。CLI 优先使用指定的文件。避免将凭据放入命令行参数、版本库、日志和模型提示词。

`OPENHEALTH_ORIGIN` 默认为 `http://127.0.0.1:18789`。使用独立端口、容器地址或受控 HTTPS 入口时，设为实际可访问的 Agent origin。CLI 仅对 `127.0.0.1`、`::1` 和 `localhost` 接受 HTTP，其他主机须使用 HTTPS。Host 与浏览器 Origin 由机主在服务端显式配置。

```bash
openhealth-cli --token-file ~/.config/openhealth/agent.token profile
export OPENHEALTH_ORIGIN=http://127.0.0.1:18789
openhealth-cli freshness
```

为 P0/P1 选择三组独立权限。Token 绑定成员，`profile` 可核对生效作用域。

| Scope | 默认与用途 |
| --- | --- |
| `memory:read` | 默认随 L1 授予，读取本成员长期画像和活跃上下文。 |
| `memory:write` | 由机主独立开启，允许增量写入、单条归档、整理和受控处理提议。 |
| `records:write` | 沿用 `can_write_records` 开关，允许归档与 P1 对话微日志。 |

旧 Token 若缺少所需记忆 scope，由机主按既有签发流程调整凭据。P0/P1 工具需客户端和服务端都支持相应能力。以部署端提供的 `profile`、工具发现和 CLI `--help` 核对。

## 命令

| 命令 | 示例 |
| --- | --- |
| `profile` | `openhealth-cli profile` |
| `freshness` | `openhealth-cli freshness` |
| `brief-context` | `openhealth-cli brief-context --date 2026-11-13` |
| `trends` | `openhealth-cli trends steps --from 2026-11-01 --to 2026-11-30 --grain week` |
| `sleep` | `openhealth-cli sleep --date 2026-11-13` |
| `workouts` | `openhealth-cli workouts --workout-type walking --limit 10` |
| `samples` | `openhealth-cli samples steps --start 2026-11-13T00:00:00Z --end 2026-11-14T00:00:00Z` |
| `write-record` | `openhealth-cli write-record --file record.json` 或从 stdin 读一份 JSON |
| `list-records` | `openhealth-cli list-records --record-type daily_brief --limit 10` |

`workouts` 与 `list-records` 支持 `--from`、`--to` 和 `--cursor`。从上一次结果原样复制 `next_cursor` 或 `prev_cursor`，并沿用同一凭据和筛选。命令正常输出为 JSON，错误信息写入 stderr 并返回非零退出码。

### P0/P1 增量命令与 MCP 工具

下表的 CLI 为 `openhealth-cli` 子命令。已有 `brief-context`、`sleep` 与 `workouts` 在相应阶段扩展原响应。工具的请求字段、作用域和结果定义见[契约](/contracts/insights_longevity_and_memory_v1.md)。

| 阶段 | CLI | MCP 工具 | 输入与用途 |
| --- | --- | --- | --- |
| P0 | `longevity` | `get_longevity_summary` | 读取长寿维度、30 天速度和改进杠杆。 |
| P0 | `memory get` | `get_member_memory` | 读取实时记忆及复合 `etag`，默认过滤过期活跃条目。 |
| P0 | `memory upsert` | `upsert_memory_entry` | 指定 `doc_type`、`section` 与 `fact`，更新时带 `entry_id`，必带 `expected_etag`。 |
| P0 | `memory archive` | `archive_memory_entry` | 指定 `entry_id` 和 `expected_etag`，可附归档原因。 |
| P0 | `memory compact` | `compact_member_memory` | 归档已过期活跃条目，可带 `expected_etag`。 |
| P0 | `memory resolve-proposal` | `resolve_memory_proposal` | 经用户明确同意后提供 `entry_id`、`action`（`accept` 或 `dismiss`）与 `expected_etag`。 |
| P1 | `experiments` | `list_experiments` | 读取实验定义及分组计数。 |
| P1 | `log-behavior` | `log_behavior` | 以明确的成员本地 `local_date`、`tag_key`、布尔 `occurred` 幂等写入 `agent_chat` 日志。 |
| P1 | `experiment-impacts` | `get_experiment_impacts` | 读取服务端统计或尚未达到的 `5/5` 进度。 |

记忆写入一次处理一项。收到冲突时重新读取并按最新内容合并，保留机主自由文本。[Markdown 格式与治理规则](/docs/markdown_memory_spec_v1.md)

## MCP 配置

支持 Streamable HTTP 的客户端使用 `POST <OPENHEALTH_ORIGIN>/agent/v1/mcp`，同时由客户端的安全配置注入 HTTP `Authorization` Bearer 请求头。以下是 stdio 客户端常见的配置结构，字段名按客户端调整。

```json
{
  "mcpServers": {
    "openhealth": {
      "command": "openhealth-cli",
      "args": ["mcp", "--stdio", "--token-file", "/path/to/private/agent.token"],
      "env": {"OPENHEALTH_ORIGIN": "http://127.0.0.1:18789"}
    }
  }
}
```

也可省略 `--token-file`，让子进程从受控环境继承 `OPENHEALTH_AGENT_TOKEN`。stdio 在本地完成握手与发现，通过同源业务端点调用工具。stdout 仅承载 JSON-RPC 消息。

## 归档与输出边界

查询结果的 `positive` 表示有非零观测，`natural_zero` 表示实测零，`missing` 表示缺项且 `value=null`。简报和趋势将缺项留空，基线仅统计已观测日，真实零值参与统计。

归档字段详见[家庭仓库契约](/contracts/family_warehouse_and_agent_v1.md#业务写回)。P0 晨间和晚间均用 `daily_brief`，`record_key` 分别为 `morning_outlook` 和 `evening_review`。弹性周复盘用 `monitoring_record` / `weekly_review_YYYY_Www`（ISO 周年与两位周号）。旧日简报继续可用 `default`，其他监测主题沿用稳定键。同一键以相同规范内容重试会保留原 ID 和时间。正文上限 16384 UTF-8 字节，`payload_json` 对象按 JCS 编码后上限 32768 字节。

仅用于个人健康记录与自我管理。输出可描述事实、趋势和缺项，医疗诊断、用药建议、治疗方案与紧急判断超出范围。使用最少的已授权数据，未经授权时将健康结果留在本机。
