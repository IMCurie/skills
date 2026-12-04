---
name: remote-ops-doctor
description: 只读诊断“在本机（开发机）编译，远程部署到 k3s 节点上 Pod 内的 systemd 服务”这条链路的环境。探查本机的工具链和 shell、当前 repo，并经 SSH 探查 k3s 节点的 kubectl 权限、目标 Pod，以及节点本机上各服务共用的 MySQL 库里属于本服务的表；对照推荐基线输出“就绪 / 阻塞 / 建议 / 风险”清单，同时写出交接文件 .remote-ops/target.json 供 ops-skill-gen 使用。适用于：准备或检查从开发机远程部署、调试 k3s 里服务的环境，做一次环境体检；问本机要装什么、配什么；检查远程节点或 Pod 的情况；要一份配置清单；ops-skill-gen 提示缺少目标信息。
compatibility: 开发机和 k3s 节点都是 Linux。开发机需要 bash、ssh、git、python3，并能用 SSH 密钥登录节点；不需要在开发机上装 kubectl。
---

# 远程部署环境诊断

场景：A 是 Linux 开发和编译机，Agent 在 A 上运行。B 是同一内网的 Linux k3s 节点，业务服务跑在 B 的某个 Pod 里，由容器内的 systemd 管理。目标链路是：A 编译 → 把产物推进 Pod → 容器内 `systemctl restart` → 看 journald 日志 → debug。

诊断回答两个问题：现在是什么样？还差什么，怎么补？

## 称呼

本文件用 A、B 指两个角色。对用户说话、提问和写清单时，一律换成具体名字，不出现“A”“B”：

- **A 的名字：** `probe_local.sh` 输出的 `hostname`。
- **B 的名字：** `probe_remote.sh` 输出的 `hostname` 原值，例如 `k3s-node-2`。用户给的 SSH 别名（例如 `b`）是连接用的地址，不是名字。第一次提到时带上别名和 IP，例如“k3s-node-2（ssh 别名 b，192.168.1.20）”。只有第 3 步之前、或者 SSH 连不上拿不到 hostname 时，才暂时用 SSH 别名称呼它。
- **还都不知道时**（比如第 1 步之前提问），说“本机”和“k3s 节点”。

B 的名字写进交接文件的 `B_NAME`，生成的运维 skill 会用它来称呼 B。

`<skill-dir>` 指本文件所在的目录。不同 Agent 的安装位置不同，例如 `~/.agents/skills/remote-ops-doctor/`，或者插件缓存目录。

## 原则

- **只读。** B 正在跑业务。三个探查脚本只读取信息。清单里的修复命令由用户执行；用户明确要求代为执行时，先逐条说明每条命令会改什么，再执行。
- **只看存在和权限。** kubeconfig、私钥、`.env` 这类文件，只检查是否存在、权限是否正确，内容不进对话。脚本输出 git remote 时已经去掉了其中的凭据。
- **先探查，再提问。** 只问探查不出来的信息，并且合并成一条消息问完。
- **不知道就写 ❔ 并说明原因。** 用户会照着清单执行，猜错比空着更糟。

## 需要用户提供的信息

用户第一次发起诊断时，往往只说一句“检查一下部署环境”。先跑完第 1 步，再对照下表决定要不要问：

| 信息 | 是否必需 | 用户没给时怎么得到 |
|---|---|---|
| B 的 SSH 别名，或者 IP + 登录用户 | 必需 | 从第 1 步输出的 `hosts` 和 `host[...]` 里找像 B 的那个 |
| 目标服务名或 Pod 名 | 可选 | 用 repo 名、Go module 名、`*.service` 文件名去匹配 Pod 列表 |
| namespace | 可选 | 同上 |
| 容器名（Pod 里有多个容器时） | 可选 | `probe_pod.sh` 的 `container_count` 和容器列表 |
| 语言和入口（repo 里有多个 main 包时） | 可选 | `probe_local.sh` 的 `main_pkgs` 和 `entry_candidates` |
| 本服务用到的数据库表 | 可选 | 第 4b 步：repo 里引用的表名和库里实际的表取交集；拿不准的表才问 |

确实需要问时，只列探查不出来的那几项，用一条消息问完，例如：

```
为了盘点从 dev-01 部署到 k3s 节点的环境，还需要你确认：
1. k3s 节点的地址：SSH 别名，或者 IP + 登录用户（例如 192.168.1.20 / ops）
2. 目标服务是下面哪一个：app/myapp-7d9f（myapp.service）、app/worker-5c2b（worker.service）
```

## 进度清单

复制下面的清单，边做边勾：

```
- [ ] 1. 探查 A 和 repo
- [ ] 2. 确定 B，测试免密登录
- [ ] 3. 探查 B
- [ ] 4. 确定目标 Pod 和服务，并探查
- [ ] 4b. 确定本服务的数据库表（不涉及数据库就跳过）
- [ ] 5. 对照基线，按模板写清单
- [ ] 6. 写交接文件，展示清单
```

## 流程

### 1. 探查 A 和 repo

在 repo 根目录执行：

```bash
bash <skill-dir>/scripts/probe_local.sh
```

输出包括：A 的 hostname（之后用它称呼 A）、系统和 shell；各工具是否已装及版本；Go 环境；当前进程的环境变量，以及从零启动的非交互 zsh 能读到什么；`~/.ssh/config` 中各 Host 解析后的配置；repo 的语言和入口；repo 里已有的 systemd unit、Dockerfile、k8s 清单、部署脚本、已生成的运维 skill 和交接文件。

repo 里已有 `.remote-ops/target.json` 时，读一下它的 `audited_at` 和 `status`。这次诊断的结果会覆盖它，在清单里注明和上次相比哪些变了。

**完成标准：** 拿到了 repo 的语言和入口，以及 B 的候选别名（或者确认需要向用户要地址）。

### 2. 确定 B，测试免密登录

B 的地址按这个顺序确定：用户给的 → 从 `hosts` 里推断 → 问用户。然后测试：

```bash
ssh -o BatchMode=yes -o ConnectTimeout=5 <B> true
```

| 结果 | 怎么处理 |
|---|---|
| 成功 | 继续第 3 步 |
| `Permission denied` | 免密登录还没配好，列为第一个 ⛔ 阻塞项。B、Pod 两部分标 ❔，直接跳到第 5 步 |
| 超时或连接被拒绝 | 网络或 sshd 有问题，同样列为 ⛔，跳到第 5 步 |

整个诊断只用密钥登录，`BatchMode=yes` 保持不变。密码登录和 sshpass 不在方案内。

### 3. 探查 B

```bash
ssh <B> 'bash -s' < <skill-dir>/scripts/probe_remote.sh
```

输出包括：B 的系统、架构、登录用户和 shell，sudo 情况，k3s 版本和服务状态，kubectl 是否免 sudo 可用，全部业务 Pod（带 label 和 owner），B 本机上的数据库（客户端、能否免密登录、有哪些库）。

**完成标准：** 拿到了 B 的 `hostname`（之后用它称呼 B）和 `kubectl_access` 的结果，并拿到了 Pod 列表；或者已经把 kubectl 不可用列为 ⛔。

### 4. 确定目标 Pod 和服务，并探查

用 repo 的特征去匹配 Pod 名和 label：Go module 名、main 包所在目录名、repo 目录名、repo 里 `*.service` 的文件名。只有一个匹配就直接用；有多个候选或者一个都没匹配上，就按上面的提问格式问用户。

```bash
ssh <B> "bash -s -- <namespace> <pod> [服务名] [容器名]" < <skill-dir>/scripts/probe_pod.sh
```

1. 第一次不带服务名。脚本会列出容器内正在运行的非系统服务和各自的 ExecStart，和 repo 对得上的那个就是目标服务。
2. 第二次带上服务名再跑，拿到 unit 文件、部署路径、这些路径所在的挂载点、服务监听的端口（`service_listen_ports`）和最近的日志。
3. Pod 里有多个容器时，带上容器名。不带的话，kubectl 会选默认容器。

如果 PID 1 不是 systemd，推荐方案就要换。按 `references/recommended.md` 第 5 节的判断规则处理，并列为 ⛔。

**完成标准：** `references/handoff.md` 第 3 节的必填字段都有了值；或者缺的那些已经记为 ⛔ / ❔，并写明了原因。

### 4b. 确定本服务的数据库表

数据库是 B 本机上的 MySQL（5.7 或 8.0），不在 Pod 里，所有服务的表都在同一个库里。这一步找出哪些表属于本服务，生成的 skill 只允许写这些表。

1. 看第 1 步的 `repo_table_refs`、`sql_files`、`db_drivers`。都没有：本服务不涉及数据库，`DB_TABLES` 写 `[]`，跳过本步。
2. 看第 3 步的数据库段。`db_login` 不是 ok 时，列为 ⚠️（配置方法见 `references/recommended.md` 第 4 节第 4 项），表名能从 repo 确定的照常填写，然后跳到第 6 项。
3. 确定库名：`databases` 只有一个就用它；有多个时用 repo 里的配置（DSN、连接串）匹配，匹配不上就问用户。
4. 探查这个库：

   ```bash
   ssh <B> "bash -s -- <库名>" < <skill-dir>/scripts/probe_db.sh
   ```

5. `repo_table_refs` 和 probe_db 列出的 `table[...]` 取交集，就是本服务的表。`repo_table_refs` 有噪声（变量名、关键字），以库里实际存在的表为准。只凭表名前缀像本服务、repo 里却没有引用的表，不要放进来，列进提问让用户确认。用户不在、没法提问时，只写 repo 里确实引用到的表，并在清单里注明“未经用户确认”。
6. 种子数据和 mock：`sql_files` 里的种子数据文件（例如 `db/seed.sql`）填 `DB_SEED`，mock 文件所在目录填 `DB_MOCK_DIR`。没有就留空，列为 ⚠️。
7. 对照基线第 5 节的数据库规则，记下风险：其他服务的表有外键指向本服务的表、账号缺写权限、缺 mysqldump。

数据库的问题都不影响部署，记为 ⚠️，不算 ⛔。

**完成标准：** `DB_TABLES` 已确定：要么是 `[]`（本服务不涉及数据库），要么每张表都在 probe_db 的输出里出现过，而且 repo 里有引用或者用户确认过。

### 5. 对照基线，按模板写清单

先读 `references/recommended.md`，逐项对照探查结果，然后严格按 `assets/report-template.md` 的结构写清单。

- **命令填真实值。** 每个 ⛔ / ⚠️ 项都给出可以直接复制执行的命令，以及对应的验证命令。
- **只推荐用得上的工具。** 交互式 TUI 会让 Agent 卡住，不在推荐范围内。用户已经装了的工具，不需要建议卸载。
- **环境变量写进非交互 shell 能读到的文件。** 用户的 shell 是 zsh 时写进 `~/.zshenv`，原因见基线文件第 3.2 节。在清单里用一句话说明即可。
- **⛔ 和 ⚠️ 的区别：** 会让部署跑不通的是 ⛔（免密登录、kubectl 权限、PID 1、找不到 Pod 或服务）；其余的都是 ⚠️。

**完成标准：** 清单里的 A、B 都已换成具体名字；模板的每一节都有内容（没有就写“无”）；每个 ⛔ / ⚠️ 都带修复命令和验证命令；没有残留的 `{…}` 或 `<…>` 占位符。

### 6. 写交接文件，展示清单

写文件前，告诉用户会写下面两个文件。它们是诊断唯一会写的文件，都在 A 本地的 repo 里：

- `.remote-ops/target.json`：按 `references/handoff.md` 填写。SSH 连不上时也要写，`status` 填 `blocked`。
- `.remote-ops/audit.md`：第 5 步写好的清单原文。

然后把清单展示给用户。清单的“下一步”指向哪里：

- `status` 为 `ready`：对 Agent 说“为这个 repo 生成运维 skill”。ops-skill-gen 会读交接文件，不用再探查一遍。
- `status` 为 `blocked`：按阻塞项逐个修复，然后重新跑一次诊断。

repo 根目录已经有 AGENTS.md、CLAUDE.md 这类 Agent 指令文件，而且其中写了部署方式时，在“风险”里指出它们可能和将来生成的运维 skill 冲突，由用户决定要不要改。诊断不修改这些文件。

## 文件

- `scripts/probe_local.sh`：在 A 的 repo 根目录执行，探查本机和 repo。
- `scripts/probe_remote.sh`：通过 `ssh <B> 'bash -s'` 在 B 上执行，探查系统和 k3s。
- `scripts/probe_db.sh`：在 B 上执行，只读探查共用库的表、外键和账号权限。第 4b 步用。
- `scripts/probe_pod.sh`：在 B 上执行，探查指定 Pod 的内部。
- `references/recommended.md`：推荐基线和判断规则。第 5 步之前读。
- `references/handoff.md`：`target.json` 的字段和 `status` 的判定规则。第 4、6 步用。
- `assets/report-template.md`：清单模板。第 5 步用。
