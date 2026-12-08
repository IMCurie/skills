# remote-ops：远程部署与调试

> 本仓库 `remote-ops` 分组的使用说明，包含 `ops-doctor` 和 `ops-skill-gen` 两个自动触发 skill。安装方式见[仓库 README](../../README.md#安装)。

在开发机上让 Coding Agent 完成从编译到上线的整套工作：编译/打包代码 → 推送到内网 k3s 节点的业务 Pod → 容器内 `systemctl restart` → 查日志、调接口、排障与安全操作本服务的 MySQL 表。

适用环境：开发机与 k3s 节点均为 Linux 且在同一内网；节点运行 k3s；业务服务跑在 Pod 内，由容器内 systemd 管理。

两个 skill 都遵循 [Agent Skills 规范](https://agentskills.io/specification)，支持 Claude Code、Codex、Cursor、pi、dsh 等 Coding Agent，且不修改 `AGENTS.md` / `CLAUDE.md`。

## 包含的 skill（自动触发）

| skill | 作用 | 产出 |
|---|---|---|
| `ops-doctor` | 严格只读诊断本机、repo、SSH、k3s 节点、目标 Pod/服务与 MySQL | 直接在对话中输出结构化报告，**不写任何本地文件** |
| `ops-skill-gen` | 调用诊断脚本确认就绪后，直接渲染项目专用运维 skill 并做只读自检 | `.agents/skills/<服务名>-ops/`（目标配置直接写入 `scripts/deploy.sh`） |

## 两者怎么配合

```
ops-doctor (doctor.py --json) ──管道──▶ ops-skill-gen (render_ops_skill.py --from -) ──▶ .agents/skills/<服务名>-ops/
      （严格只读，不落盘）                      （阻塞即停；已有目录先 --diff）                 （日常部署 / 回滚 / 排查 / DB）
```

- 不再生成 `.remote-ops/audit.md` 或 `.remote-ops/target.json`，repo 内零中间垃圾文件。
- 后续环境或数据库变化需要更新 `<服务名>-ops` 时，`doctor.py` 会直接从已有 `deploy.sh` 读取上次的节点配置并重新探查。

## 怎么用

两个 skill 均为自动触发，直接说人话即可：

1. **检查环境**：`检查一下部署到 k3s 节点的环境，ssh 别名是 b`。如果有阻塞项，对话中会直接给出可复制的修复命令和验证命令。
2. **生成或更新运维 skill**：`为这个 repo 生成运维 skill`（或 `环境修好了，重新检查并生成` / `服务用上 MySQL 了，更新 myapp-ops`）。
3. **日常部署与排障**：直接说“部署”、“部署 xx 分支”、“回滚”、“/sum 偶尔 500 帮查下”、“查下 xx 表”、“导一批测试数据”，Agent 会自动触发 `.agents/skills/<服务名>-ops/`。

## 安装

两个 skill 属于同一插件分组，一起安装（见[仓库 README](../../README.md#安装)）：
- Claude Code：`claude plugin install remote-ops@imcurie-skills`
- 通用 Agent 目录：`scripts/install.sh -a agents -p remote-ops`

## 安全性

- **诊断严格只读**：不在 k3s 节点做任何改动，也不在本机 repo 写入任何文件。
- **更新不覆盖手改内容**：重新生成前先 `--diff`，发现人工修改会停下来确认。
- **不固化明文凭据**：只保存 SSH 别名，数据库密码通过 `~/.my.cnf` 或 `DB_PASS_CMD` 动态获取；写库前自动快照，只允许写本服务的业务表（自动排除迁移元表）。

## 测试

端到端测试（Docker 内真实 k3s + systemd + MySQL 5.7，覆盖 `pi` 与 `dsh`）位于 [tests/remote-ops/e2e/](../../tests/remote-ops/e2e/RESULTS.md)。
