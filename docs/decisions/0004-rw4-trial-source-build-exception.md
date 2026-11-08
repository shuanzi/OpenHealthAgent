# 0004：RW4 Trial 私有源码构建的合成验收例外

> 后续部署目标在明确范围内由 [0005 密文中转＋Mac 本地处理](0005-railway-ciphertext-relay-mac.md)替代；本决定保留原适用范围和历史依据，不以新路线回填旧方案验收。当前停点见 [STATUS](../STATUS.md)。

2026-11-07 用户选择 Trial＋私有 GitHub 源码构建，不升级 Pro。此决定补充 [0003](0003-railway-encrypted-synthetic-storage.md)，只适用于本轮 RW4 合成验收；当前授权为合同、方案及本地准备，远端配置与部署须在汇报后另行确认。

私有 GitHub 仓库部署与私有 Docker registry 拉取是不同来源。保持 shuanzi/OpenHealthAgent 私有，授权 Railway 读取最终审核提交并在其平台构建，不公开源码或镜像；不把 registry 的 Pro 条件套用于 GitHub 源码。四个服务固定同一完整 commit SHA，关闭自动跟随分支部署，禁止 Deploy Latest Commit 代替指定版本。

正式目标仍是私有、固定 digest 的预构建镜像，构建环境不持有 DB key。本轮接受的例外是：Railway sealed variable 同时提供给 builds 和 deployments；一次性合成 DB key 也在这一平台信任边界内。Dockerfile 不声明或使用密钥 ARG/ENV、不复制凭据文件；用合成哨兵检查可见构建日志、镜像配置/历史和全部可取得文件层。这些检查不能证明平台构建系统从未取得密钥，未观察到的平台缓存、内部日志与历史变量保留继续标为未知。

保持 SQLCipher、设备 HMAC、持久防重放/撤销、按服务隔离凭据、双入口和独立 worker。独立项目、4 个单实例服务、2 个新卷；执行前回读实际 Trial 配额与余额。仅合成数据、一次性测试密钥、确定性 worker、零模型调用，Edge Rules 暂缓。卷初始化先验证资源身份与空卷 allowlist，再降权执行，不放进 pre-deploy，不随业务启动自动建库。

验收分别记录功能链路、数据保护行为、构建隔离证据限制。正式无密钥构建目标在本例外下不算通过；远端、平台删除保留与当前签名 iPhone 等条件缺失时 RW4 仍为 PARTIAL。真实数据、RW5/RW6、升级收费、公开发布、备份恢复均不由本例外授权。

具体配置与步骤见[执行准备](../deployment/rw4_remote_readiness.md)，行为要求见[合同](../../contracts/post_p6_cloud_storage_security.md)。平台依据：[GitHub 来源与私有镜像](https://docs.railway.com/services#service-source)、[关闭自动部署](https://docs.railway.com/deployments/github-autodeploys#disable-automatic-deployments)、[sealed 变量](https://docs.railway.com/variables#sealed-variables)、[Docker 构建变量](https://docs.railway.com/builds/dockerfiles#using-variables-at-build-time)。
