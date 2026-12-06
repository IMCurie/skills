# 交接文件 `.remote-ops/target.json`

由 ops-doctor 生成，供 ops-skill-gen 通过 `render_ops_skill.py --from` 读取。两个 skill 各保留一份相同副本。

## 目录
1. 位置与约定
2. 示例
3. 字段定义
4. status 判定规则

## 1. 位置与约定

- 路径位于 repo 根目录 `.remote-ops/target.json`。
- 同目录的 `audit.md` 保存本次诊断清单原文，结构见 ops-doctor 的 `assets/report-template.md`。
- 文件仅记录 SSH 别名，不保存 IP 和 SSH 私钥；数据库密码优先通过 `DB_PASS_CMD` 动态获取或走 `~/.my.cnf`。
- `.remote-ops/` 记录单次诊断快照，建议加入 `.gitignore`。
- 探查不到的字段不填写、不猜测；未用到语言对应的字段留空字符串。

## 2. 示例

```json
{
  "audited_at": "2026-12-04",
  "status": "ready",
  "blockers": [],
  "risks": ["R1 repo 的 deploy/myapp.service 与容器内 unit 的 ExecStart 不一致"],
  "SSH_HOST": "b", "B_NAME": "k3s-node-2",
  "NS": "app", "SELECTOR": "app=myapp", "CONTAINER": "",
  "SERVICE": "myapp.service", "SERVICE_PEERS": [], "LANG": "go",
  "REMOTE_BIN": "/usr/local/bin/myapp", "GO_PKG": "./cmd/myapp",
  "REMOTE_SRC": "", "PY_SRC": "", "PY_BIN": "",
  "GOARCH": "amd64", "B_ARCH": "x86_64", "K3S_VERSION": "k3s version v1.31.4+k3s1",
  "PERSISTENT": "no", "HAS_TAR": "yes",
  "API_PORT": "8080",
  "DB_KIND": "mysql", "DB_VIA": "host", "DB_HOST": "", "DB_PORT": "", "DB_SOCKET": "", "DB_USER": "", "DB_PASS_CMD": "",
  "DB_NAME": "appdb", "DB_TABLES": ["myapp_items", "myapp_orders"], "DB_TABLES_VERIFIED": "yes",
  "DB_SEED": "db/seed.sql", "DB_MOCK_DIR": "db/mock"
}
```

## 3. 字段定义

小写字段为元信息；大写字段原样作为模板变量传入生成物。

| 字段 | 必填 | 含义 | 来源 |
|---|---|---|---|
| `audited_at` | 是 | 诊断日期 `YYYY-MM-DD` | — |
| `status` | 是 | `ready` 或 `blocked`，见第 4 节 | — |
| `blockers` | 是 | 与清单阻塞项一一对应，每项写“编号 标题”，如 `B1 在 k3s-node-2 的 ~/.bashrc 第 1 行导出 KUBECONFIG`；`ready` 时为空数组 | 诊断清单 |
| `risks` | 是 | 与清单风险项一一对应，格式同 `blockers`；ops-skill-gen 交付时会提醒尚未处理的风险；没有时为空数组 | 诊断清单 |
| `SSH_HOST` | 是 | k3s 节点的 SSH 别名 | 用户指定，不从 `hosts` 推断 |
| `B_NAME` | 否 | 节点面向用户的显示名，取 `probe_remote.sh` 输出的 `hostname` 原值如 `k3s-node-2`；仅在 SSH 不通时回退为 SSH 别名 | `probe_remote.sh` |
| `NS`、`SELECTOR` | 是 | Pod 的 namespace 与 label selector，如 `app=myapp` | `probe_remote.sh` 的 Pod 列表 |
| `CONTAINER` | 多容器时 | 容器名；单容器写空字符串 | `probe_pod.sh` 的 `container_count` |
| `SERVICE` | 是 | 容器内主 systemd 服务名 | `probe_pod.sh` 的运行中服务 |
| `SERVICE_PEERS` | 否 | 与主服务共用同一代码/二进制、部署/回滚/重启时须联动重启的伴随服务名数组（如 `["pluto-rpc.service"]`）；没有时写 `[]` 或空字符串 | `probe_pod.sh` 的运行中服务 |
| `LANG` | 是 | `go` 或 `py` | `probe_local.sh` 的 Repo 段 |
| `REMOTE_BIN`、`GO_PKG` | Go 项目 | 容器内二进制路径；本地 main 包路径 | `ExecStart`；`main_pkgs` |
| `REMOTE_SRC`、`PY_SRC` | Python 项目 | 容器内代码目录；本地源码目录 | `ExecStart` / `WorkingDirectory`；repo 结构 |
| `PY_BIN` | 否 | Python 项目在本机做语法检查的解释器，默认 `python3`；Python 2 项目填本机 Python 2 路径（如 `python2` 或 `/home/user/.local/python2/bin/python2`） | `probe_local.sh` 与 `probe_pod.sh` 的 `python_version` |
| `GOARCH` | 是 | `amd64` 或 `arm64`，按容器 `arch` 换算 | `probe_pod.sh` 的 `arch` |
| `B_ARCH`、`K3S_VERSION` | 是 | 节点 `uname -m` 与 k3s 版本行（`render_ops_skill.py` 据此判断是否启用 `kubectl exec --quiet`） | `probe_remote.sh` |
| `PERSISTENT` | 是 | 部署路径挂载在卷写 `yes`，在 `/` overlay 写 `no` | `probe_pod.sh` 的 `mount[...]` |
| `HAS_TAR` | Python 项目 | 容器内有没有 tar：`yes` 或 `no`；没有时用容器内 python 解包 | `probe_pod.sh` 的 `tool[tar]` |
| `DB_KIND` | 涉及数据库时 | `mysql`，支持 5.7 与 8.0 | `probe_remote.sh` 或 `probe_pod.sh` |
| `DB_VIA` | 否 | 执行 `mysql` / `mysqldump` 的位置：`host`（默认，留空等同 `host`，在 k3s 节点宿主机执行）或 `pod`（在目标 Pod 容器内执行） | `probe_remote.sh` / `probe_pod.sh` |
| `DB_HOST`、`DB_PORT`、`DB_SOCKET`、`DB_USER` | 否 | MySQL 连接地址、端口、Unix socket 路径（如 `/var/run/mysqld/mysql.sock`）与用户名；**走 socket 时填 `DB_SOCKET` 并留空 `DB_HOST`（或填 `localhost`）**，避免传非 localhost `-h` 强制走 TCP | 容器配置、启动脚本或 `probe_db.sh` 的 `socket:` |
| `DB_PASS_CMD` | 否 | 在 `DB_VIA` 对应环境执行、从 stdout 输出数据库密码的命令（如 `/sf/bin/passwd-tool -user root`）；留空则走 `~/.my.cnf` 或免密 | 容器启动脚本、平台工具或配置文件 |
| `DB_NAME` | 涉及数据库时 | 本服务使用的 MySQL 库名（共享库或独立库） | `probe_remote.sh` 或 `probe_db.sh` 的 `databases`，多库时对照配置或询问用户 |
| `DB_TABLES` | 涉及数据库时 | 本服务的业务表名 JSON 数组，写操作仅限这些表（**排除 `migrate_version`、`alembic_version`、`schema_migrations` 等迁移元表**）；不涉及数据库写 `[]` | `probe_db.sh` 实查核对结果 |
| `DB_TABLES_VERIFIED` | 涉及数据库时 | `yes`（已进库实查核对）或 `no`（尚未进库核对，仅从代码推断） | `probe_db.sh` |
| `DB_SEED`、`DB_MOCK_DIR` | 否 | 相对 repo 根目录的种子数据 SQL 文件与 mock SQL 目录 | `probe_local.sh` 的 `sql_files`、`db_dirs` |
| `API_PORT` | 否 | 服务对外监听的 HTTP 端口，供 `D api` 使用；多端口无法判断时询问用户 | 带服务名调用 `probe_pod.sh` 的 `service_listen_ports` |

## 4. status 判定规则

以下条件全部满足才写 `ready`，否则写 `blocked` 并将不满足项逐条写入 `blockers`：

- 本机具备 ops-doctor `references/recommended.md` 第 2.1 节的必需工具：全部项目需要 ssh、bash、git、python3；Go 项目另需 go；Python 项目另需 tar。
- 本机可通过 `ssh -o BatchMode=yes <SSH_HOST> true` 免密登录节点。
- 节点登录用户无需 sudo 即可执行 kubectl。
- 目标 Pod 已确定且 `SELECTOR` 可唯一选中对应服务。
- Pod 的 PID 1 为 systemd，且目标 `SERVICE` 为 active 状态。
- 第 3 节全部必填字段均已探查到。

风险和建议不影响 `status`，数据库问题也不影响。

SSH 无法连通时仍需写出该文件：保留已知字段，`status` 置为 `blocked`。ops-skill-gen 读到 `blocked` 后会原样输出 `blockers` 并停止生成。
