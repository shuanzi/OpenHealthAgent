# health-server

P0 仅创建本地 health-server 的目录入口，用于后续阶段放置 ingest API、本地 SQLite / SQLCipher 仓库、summary、diagnostics 和 audit 相关实现。

本目录在 P0 不包含业务实现，不启动 FastAPI 服务，不执行 HMAC 校验，不写入数据库。
