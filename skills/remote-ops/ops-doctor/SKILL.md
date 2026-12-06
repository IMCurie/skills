---
name: ops-doctor
description: 只读诊断从开发机编译并远程部署到 k3s 节点 Pod 内 systemd 服务的链路环境，探查本机工具链、当前 repo、k3s 节点权限、目标 Pod 及 MySQL（宿主机或容器内）中属于本服务的表，输出配置清单与阻塞项。适用于准备或体检远程部署环境、确认本机或远程节点缺少哪些配置，或 ops-skill-gen 提示缺少目标信息时。
compatibility: 开发机和 k3s 节点均为 Linux。开发机需要 bash、ssh、git、python3，并支持 SSH 密钥登录节点；开发机不需要安装 kubectl。
---

# 远程部署环境诊断

目标链路：本机编译代码 → 推送产物至同内网 k3s 节点的业务 Pod → 容器内 `systemctl restart` → 查看 journald 日志与排查。

本次诊断回答两个问题：当前环境是什么状态，还缺什么以及如何补齐。

`<skill-dir>` 指本文件所在目录，例如 `~/.agents/skills/ops-doctor/` 或插件缓存目录。

## 称呼规则

对用户提问、汇报和撰写清单时，一律使用具体主机名：

- **本机**：使用 `probe_local.sh` 输出的 `hostname`。
- **k3s 节点**：使用 `probe_remote.sh` 输出的 `hostname` 原值，例如 `k3s-node-2`。用户提供的 SSH 别名仅用于连接，不作为主机名。首次提及节点时附上别名与 IP，例如 `k3s-node-2，SSH 别名 b，192.168.1.20`。仅在第 3 步前或 SSH 无法连通时暂用 SSH 别名。
- 尚未获取名称时，称"本机"和"k3s 节点"。

节点的真实 hostname 写入交接文件的 `B_NAME`，供后续生成的运维 skill 使用。

## 基本原则

- **严格只读**：k3s 节点正在运行业务，探查过程只读取状态，不修改、不安装、不重启任何东西。修复命令由用户执行；若用户明确要求代为执行，先逐条说明影响再运行。
- **开发环境放开配置读取**：诊断面向开发环境，可直接读取配置文件、`.env`、systemd unit、容器内初始化脚本（如 `func-mysql.sh`）并调用平台凭据工具来定位连库方式与排查问题，不要因为担心敏感信息而中途停下。
- **先探查再提问**：仅询问无法自动探查的信息，并合并在一条消息中问完。
- **未知即标未探查**：无法确认的范围在清单中标 `[?]` 并说明原因，绝不猜测。

## 需要用户提供的信息

| 信息 | 说明 |
|---|---|
| k3s 节点的 SSH 连接方式：SSH 别名，或 IP 与登录用户 | 必需，只能由用户指定 |

不要从 `~/.ssh/config` 推断节点：其中可能配了多台主机，无法判断哪台是 k3s 节点。用户发起诊断时未指明节点的，跑完第 1 步后立即提问，得到回答前不进入第 2 步，后续探查全部依赖这台节点。

**提问方式**：Agent 提供提问工具时（如 Claude Code 的 `AskUserQuestion`）用工具提问，把第 1 步 `hosts` 中的别名列为选项，并允许用户改填 IP 与登录用户。没有提问工具时直接在回复中提问，然后结束本轮等待回答：

```text
为盘点从 dev-01 部署到 k3s 节点的环境，请告诉我 k3s 节点的 SSH 连接方式：
- SSH 别名（~/.ssh/config 中现有：b、gitlab、jump），或
- IP 与登录用户，例如 192.168.1.20 / ops
```

其余信息全部靠探查获得，不作为前置输入：语言与入口（第 1 步）、目标 Pod、服务与容器（第 4 步）、库名与本服务的表（第 4b 步）。仅当探查出多个候选或匹配不上时，才在对应步骤列出候选让用户选，提问方式同上。

## 进度清单

复制以下清单，边执行边勾选：

```markdown
- [ ] 1. 探查本机与 repo
- [ ] 2. 确定 k3s 节点，测试 SSH 免密登录
- [ ] 3. 探查 k3s 节点
- [ ] 4. 确定目标 Pod 与服务并探查
- [ ] 4b. 确定本服务的数据库表，不涉及数据库则跳过
- [ ] 5. 对照基线，按模板撰写清单
- [ ] 6. 写交接文件，回复摘要
```

## 诊断流程

### 1. 探查本机与 repo

在 repo 根目录执行，用户已指明节点时带上 `<SSH_HOST>`，以便同时输出该节点的 SSH 生效配置：

```bash
bash <skill-dir>/scripts/probe_local.sh [<SSH_HOST>]
```

重点提取本机 `hostname`、系统与 shell、非交互 shell 环境变量、工具版本、`~/.ssh/config` 的 Host 列表、repo 语言与入口，以及已有的 unit/部署配置和数据库线索。

若 repo 中已存在 `.remote-ops/target.json`，读取其 `audited_at` 与 `status`。本次诊断会覆盖该文件，并在清单中注明相对上次的变化。

**完成标准**：已获取 repo 语言与入口；用户未指明 k3s 节点时，已按"需要用户提供的信息"提问。

### 2. 确定 k3s 节点，测试 SSH 免密登录

`<SSH_HOST>` 取用户指定的节点，不自行选取 `hosts` 中的别名。第 1 步未带 `<SSH_HOST>` 时，先补查它的 SSH 生效配置：

```bash
bash <skill-dir>/scripts/probe_local.sh --ssh-only <SSH_HOST>
```

随后测试连通性：

```bash
ssh -o BatchMode=yes -o ConnectTimeout=5 <SSH_HOST> true
```

| 结果 | 处理方式 |
|---|---|
| 成功 | 进入第 3 步 |
| `Permission denied` | 免密登录未就绪，列为 B1；节点与 Pod 部分标 `[?]`，直接跳至第 5 步 |
| 超时或连接被拒绝 | 网络或 sshd 异常，列为阻塞项，跳至第 5 步 |

全程使用密钥登录并保持 `BatchMode=yes`，不使用密码登录或 sshpass。

### 3. 探查 k3s 节点

```bash
ssh <SSH_HOST> 'bash -s' < <skill-dir>/scripts/probe_remote.sh
```

重点提取节点 `hostname`、系统与架构、sudo 与 `kubectl_access` 状态、业务 Pod 列表，以及节点本机 MySQL 的客户端、免密登录状态和库列表。

**完成标准**：已获取节点真实 `hostname`、`kubectl_access` 状态与 Pod 列表，或已将 kubectl 不可用记为阻塞项。

### 4. 确定目标 Pod 与服务并探查

用 Go module 名、main 包目录名、repo 目录名和 `*.service` 文件名匹配 Pod 名与 label。唯一匹配直接采用；多个候选或无匹配时列出候选询问用户，例如"app/myapp-7d9f 的 myapp.service，还是 app/worker-5c2b 的 worker.service"，提问方式见"需要用户提供的信息"。

```bash
ssh <SSH_HOST> "bash -s -- <namespace> <pod> [服务名] [容器名]" < <skill-dir>/scripts/probe_pod.sh
```

1. 首次调用不带服务名，列出容器内运行中的非系统服务及其 `ExecStart`，找出与 repo 对应的目标服务；若同一代码目录/二进制还被其他 unit 使用（如 `xxx-api.service` + `xxx-rpc.service`），把伴随服务记入 `SERVICE_PEERS`。
2. 二次调用带上服务名，获取 unit 文件、部署路径、挂载点、监听端口 `service_listen_ports` 及近期日志；同时留意 unit 里的 `ExecStartPre`/`ExecStartPost` 是否有外部副作用（如同步路由到网关）。
3. 多容器 Pod 需传入容器名，否则 kubectl 默认选中首个容器。
4. Python 项目核对容器内 `python3_version` / `python_version`：若容器跑的是 Python 2，把本机可用的 Python 2 解释器路径填入 `PY_BIN`。

若容器 PID 1 不是 systemd，推荐方案不再适用，按 `references/recommended.md` 第 5 节规则处理并列为阻塞项。

**完成标准**：`references/handoff.md` 第 3 节的必填字段全部有值，或缺失项均已记为阻塞项或标 `[?]` 并写明原因。

### 4b. 确定本服务的数据库表

数据库为 MySQL 5.7 或 8.0（可能各服务共用同一库，也可能是本服务独立库；访问入口可能在 k3s 节点宿主机，也可能在目标 Pod 容器内）。本步确定连库方式与归属本服务的业务表，后续生成的运维 skill 仅允许写这些表。

1. 检查第 1 步的 `repo_table_refs`、`sql_files`、`db_drivers`，以及容器内配置是否有数据库线索。全部为空则本服务不涉及数据库，`DB_TABLES` 写 `[]` 并跳过本步。
2. 确定数据库访问路径（`DB_VIA` / `DB_HOST` / `DB_PORT` / `DB_SOCKET` / `DB_USER` / `DB_PASS_CMD`），**宿主机连不上时不要放弃，继续查容器内**：
   - **优先看宿主机**：若第 3 步 `db_login` 为 `ok`，采用 `DB_VIA=host`（无需额外连接参数）。
   - **宿主机失败时转查容器内**：不要急着建议在宿主机建 `~/.my.cnf`（宿主机可能无 `sudo`、无凭据工具，凭据和域名解析只在容器里）。检查第 4 步 `probe_pod.sh` 的 `tool[mysql]`、`container_my_cnf`、`container_mysql_hosts`、`container_db_login`；若仍未登录，直接进容器只读查看服务配置文件、systemd unit、部署/初始化脚本（如 `func-mysql.sh`、`/etc/`、`/sf/` 等）和平台凭据工具（如 `passwd-tool`），以及容器环境变量，找出可用的地址、socket、用户和取密命令。找到后设 `DB_VIA=pod`（若该方式在宿主机也可用则可设 `host`），并记下 `DB_HOST`、`DB_PORT`、`DB_SOCKET`、`DB_USER`、`DB_PASS_CMD`。注意：若走本地 Unix socket（如 `probe_db.sh` 的 `mysqldump_test` 提示需要 `-S <socket>`），填写 `DB_SOCKET` 并留空 `DB_HOST`（或填 `localhost`），避免客户端被强制走 TCP。
   - **仅当宿主机与容器内都确实找不到可用连接路径时**，才将数据库登录列为建议项（按实际环境给修复建议，见 `references/recommended.md` 第 4 节第 4 项），把从 repo 推断的表名暂填入 `DB_TABLES` 且设 `DB_TABLES_VERIFIED=no`，并在清单中明确注明"未经库内实查"，随后跳至第 6 项。
3. 确定库名：若还没有 `databases` 列表，先不带库名运行一次 `probe_db.sh` 获取。`databases` 仅有一个时直接选用；有多个时对照 repo 或容器内服务配置中的 DSN 匹配，匹配不上再询问用户。
4. 探查目标库（按实际路径选宿主机或 `--pod` 模式，按需带连接参数）：
   ```bash
   # 宿主机模式
   ssh <SSH_HOST> "bash -s -- <库名>" < <skill-dir>/scripts/probe_db.sh
   # 容器内模式（示例：带地址、用户和动态取密命令）
   ssh <SSH_HOST> "DB_HOST=<地址> DB_USER=<用户> DB_PASS_CMD='<取密命令>' bash -s -- --pod <namespace> <pod> [-c <容器>] <库名>" < <skill-dir>/scripts/probe_db.sh
   ```
5. 确定 `DB_TABLES` 并排除迁移元表：
   - **共享库**：对 `repo_table_refs` 与 `probe_db.sh` 输出的 `table[...]` 取交集。仅表名前缀相似但 repo 未引用的表不直接收入，列给用户确认；无法交互时仅保留 repo 明确引用的表并注明"未经用户确认"。
   - **独立库**（库名与本服务对应）：以库中实际存在的表为准，对照 `repo_table_refs` 核对差集。
   - **必须排除迁移版本元表**：`migrate_version`、`alembic_version`、`schema_migrations`、`flyway_schema_history`、`django_migrations`、`goose_db_version` 等（`probe_db.sh` 的 `migration_tables` 行也会提示）**绝不放入 `DB_TABLES`**，避免 `db-reset` 清空迁移记录；在清单中注明已排除的元表。
   - 进库核对完成后设 `DB_TABLES_VERIFIED=yes`。
6. 将 `sql_files` 中的种子数据文件如 `db/seed.sql` 填入 `DB_SEED`，mock SQL 目录填入 `DB_MOCK_DIR`；缺失则留空并列为建议项。
7. 对照 `references/recommended.md` 第 5 节检查数据库风险：其他服务/其他库的外键指向本服务表（`fk:`）、账号缺少写权限、缺少 `mysqldump`，以及服务自身配置文件中的数据库账号能否实际登录（若配置密码已失效但仅靠存量连接撑着，列为风险项）。

数据库相关问题不影响部署，不计入阻塞项；按 `references/recommended.md` 第 5 节的“级别”列记为风险或建议。

**完成标准**：`DB_TABLES` 已确定为 `[]`，或已完成 `probe_db.sh` 实查（排除迁移元表且 `DB_TABLES_VERIFIED=yes`），或宿主机与容器内均确认无可用连接路径并标明 `DB_TABLES_VERIFIED=no`。

### 5. 对照基线，按模板撰写清单

先读取 `references/recommended.md`，逐项对照探查结果；再读 `assets/report-template.md`，按其中的分级规则和示例写清单。

1. **列出发现**：每条探查结果按 `references/recommended.md` 第 5 节的“级别”列归为阻塞、风险、建议或事实。表里没有的情况，用模板“分级”一节的三个判定问题归类。
2. **删条目**：去掉模板“删掉这几类条目”列出的五类，事实移入“环境现状”。
3. **补字段**：阻塞和风险写齐影响、证据、修复、验证；修复命令填真实 IP、用户、路径和版本号，只用现有工具能执行的做法。
4. **排序编号**：阻塞按修复顺序编 `B1…`，风险按影响大小编 `R1…`，建议按收益编 `S1…`。

推荐时注意：

- **只推荐非交互工具**：交互式 TUI 会阻塞 Agent，不予推荐；用户已安装的工具无需建议卸载。
- **只推荐与 repo 语言相关的工具**：`references/recommended.md` 第 2.2 节按“适用”列筛选；不要建议往正在运行的业务 Pod 容器内执行 `pip install` 等改动环境的命令。
- **环境变量写入非交互 shell 可读文件**：用户使用 zsh 时写入 `~/.zshenv`，原因见 `references/recommended.md` 第 3.2 节，清单中一句话说明即可。

**完成标准**：清单全部使用具体主机名；doctor 块覆盖全部检查范围；每个阻塞和风险项都有四个字段，修复与验证命令可直接执行；没有“修复：无”的条目；无残留 `{…}` 或 `<…>` 占位符。

### 6. 写交接文件，回复摘要

写文件前先告知用户即将写入的两个本地文件，它们位于本机 repo 内，也是本次诊断仅会写入的文件：

- `.remote-ops/target.json`：按 `references/handoff.md` 规范写入，`blockers`、`risks` 与清单的 B、R 编号一一对应。SSH 不通时同样写入，`status` 设为 `blocked`。
- `.remote-ops/audit.md`：第 5 步完成的清单原文。

随后按模板里的“摘要”格式回复用户，不超过 20 行，不贴整份清单。

若 repo 根目录存在 `AGENTS.md` 或 `CLAUDE.md` 且包含部署说明，在清单中列一条风险，提示其可能与后续生成的运维 skill 冲突，由用户自行决定是否调整，诊断过程不修改这些文件。
