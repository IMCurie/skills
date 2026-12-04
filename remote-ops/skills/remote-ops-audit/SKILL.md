---
name: remote-ops-audit
description: 盘点“从 A 机器远程操作 B 机器”的部署和调试环境，并给出推荐配置清单。先在 A 上检查当前 repo（Go/Python、入口、systemd unit）以及 A 本机的工具链和 shell 配置，再通过 SSH 连到 B，只读探查 k3s、kubectl 权限、目标 Pod 里的 systemd 服务和运行环境，最后对照推荐基线输出“已就绪 / 缺失 / 风险”清单，并把目标信息保存到 .claude/remote-ops/target.json，供 deploy-skill-gen 生成部署 skill。只要用户提到从 A 操作 B、远程编译替换重启看日志的环境准备、A 上要装什么配什么、检查 B 的情况、k3s Pod 里 systemd 服务怎么部署、要一份配置清单等，即使没说“审计”或“盘点”，也应使用。
---

# A → B 远程运维环境盘点

## 适用场景

- A 是开发和编译机，Agent 运行在 A 上。
- B 是同一内网的 k3s 节点，业务服务跑在 B 的某个 Pod 里，由容器内的 systemd 管理。
- 目标流程：A 编译 → 把产物推进 Pod → 在容器内 `systemctl restart` → 看 journald 日志 → debug。

这个 skill 要回答两个问题：现在是什么样？还差什么，怎么补？

## 原则

- **只读探查。** B 是在跑业务的机器，三个探查脚本都不安装、不修改、不重启任何东西。清单里的修复命令由用户确认后再执行。只有用户明确要求时才代为执行，而且执行前逐条说明会改什么。
- **不把敏感内容带进对话。** 不 cat kubeconfig、私钥、.env 等文件，只检查它们是否存在、权限是否正确。脚本输出 git remote 时已经去掉其中的凭据。
- **能探查到的就不问用户。** 只有探查不出来的才问，比如 B 的地址，或者有多个候选 Pod 时选哪个。一次把问题问完。
- **探查失败的项目标“未知”并写明原因，不要猜。** 清单是用户要照着执行的，猜错比空着更糟。

## 流程

下面的 `<skill>` 指本 skill 所在的目录。

### 1. 探查 A 和当前 repo

在 repo 根目录执行：

```bash
bash <skill>/scripts/probe_local.sh
```

输出包括：A 的系统和 shell、各工具是否已装及版本、Go 环境、Agent 环境变量（以及从零启动的非交互 zsh 能读到什么）、`~/.ssh/config` 中各 Host 解析后的配置、repo 的语言和入口、repo 里的 systemd unit / Dockerfile / k8s 清单 / 已有的 deploy.sh 和 CLAUDE.md。

### 2. 确定 B 并测试连接

- 用户给了主机名或别名，就用用户给的。否则从第 1 步输出的 `hosts` 和 `host[...]` 行里找像 B 的那个。还不确定，就问用户 B 的 IP 和登录用户。
- 测试连接：`ssh -o BatchMode=yes -o ConnectTimeout=5 <B> true`
  - **成功**：继续下一步。
  - **Permission denied**：说明还没配好密钥免密登录。这本身就是清单的第一项。B 的部分标记为“未探查”，继续完成 A 和 repo 的部分。不要尝试密码登录或 sshpass。
  - **超时或拒绝连接**：网络或 sshd 有问题，同样标记 B 未探查，继续完成其余部分。

### 3. 探查 B

```bash
ssh <B> 'bash -s' < <skill>/scripts/probe_remote.sh
```

输出包括：B 的系统、架构、登录用户和 shell、sudo 情况、k3s 版本和服务状态、kubectl 是否免 sudo 可用、全部业务 Pod（带 label 和 owner）。

### 4. 找到目标 Pod 并探查

用 repo 的信息去匹配第 3 步列出的 Pod 名和 label：Go module 名、main 包目录名、repo 目录名、repo 里 `*.service` 的文件名。

- 唯一匹配：直接用。
- 有多个候选或没有匹配：把候选列出来问用户。

```bash
ssh <B> "bash -s -- <namespace> <pod> [服务名] [容器名]" < <skill>/scripts/probe_pod.sh
```

- 还不知道服务名时先不传。脚本会列出容器内正在运行的非系统服务及各自的 ExecStart，能和 repo 对上的就是目标服务。确定后带上服务名再跑一次，拿到 unit 文件、二进制或代码路径、这些路径在哪个挂载点上、最近日志。
- 如果 Pod 里有多个容器，要带上容器名，否则 kubectl 会选默认容器。
- 如果 PID 1 不是 systemd，推荐方案要改变。见 `references/recommended.md` 的判断规则。

### 5. 对照基线生成清单

先读 `references/recommended.md`，再逐项对照探查结果。用用户的语言输出，格式如下：

```
# A → B 远程运维配置清单
> 一行概括：探查时间、B 的地址、目标 Pod / 服务

## 现状摘要
3 到 6 行：repo 的语言和入口；A 的系统和 shell；B 的 k3s 版本和架构；
目标服务的运行方式（PID 1、ExecStart、代码路径、路径在不在卷上）。

## A 上的 CLI
| 工具 | 状态 | 说明 / 安装命令 |

## A 上的配置
- [x] 已就绪的项（一行带过）
- [ ] 缺失的项 + 可直接复制执行的命令

## B 上的配置
（格式同上）

## 目标 Pod / 服务
deploy.sh 需要的变量及探查到的实际值：KUBE_HOST、NS、SELECTOR、CONTAINER、
SERVICE、REMOTE_BIN 或 REMOTE_SRC、GOARCH

## 风险与注意
只列这次真正探查到的问题。

## 下一步
最多 3 条，按执行顺序排。最后一条是验证命令。
```

写清单的要求：

- **篇幅给缺失项和风险。** 已就绪的项一行带过。用户最需要知道的是还差什么。
- **命令里填真实值。** 每个缺失项都给出可以直接执行的命令，填好探查到的 IP、用户、路径、版本号。确实探查不到的值，说明为什么探查不到，不要留一个 `<占位符>` 让用户自己猜。
- **只推荐用得上的工具。** 不推荐交互式 TUI、sshpass 这类工具。用户已经装了的也不用建议卸载，不碍事。
- **配置写进 shell 能读到的地方。** 用户的 shell 是 zsh 时，环境变量写进 `~/.zshenv`。原因写在基线文件里，在清单里一句话说明即可。

### 6. 保存目标信息，交给 deploy-skill-gen

找到目标 Pod 和服务之后，把信息写进 `.claude/remote-ops/target.json`。这是审计唯一会写的文件，而且只写在 A 本地的 repo 里。它的作用是把审计结果交给 deploy-skill-gen，让后者生成项目专用的 deploy skill 时不用再探查一遍。写之前告诉用户会写这个文件。

```json
{
  "audited_at": "2026-12-04",
  "SSH_HOST": "b", "NS": "app", "SELECTOR": "app=myapp", "CONTAINER": "",
  "SERVICE": "myapp.service", "LANG": "go",
  "REMOTE_BIN": "/usr/local/bin/myapp", "GO_PKG": "./cmd/myapp",
  "REMOTE_SRC": "", "PY_SRC": "",
  "GOARCH": "amd64", "B_ARCH": "x86_64", "K3S_VERSION": "k3s version v1.31.4+k3s1",
  "PERSISTENT": "no", "HAS_TAR": "yes", "HAS_SHA256SUM": "yes"
}
```

各字段怎么填：

- 所有值都来自第 1 到第 4 步的探查结果。
- `PERSISTENT`：目标路径的挂载点是卷就填 `yes`，是 `/`（overlay）就填 `no`。
- 没用到的语言对应的字段留空字符串。
- 探查不到的值不要写进去。目标没有完全确定时（比如 SSH 连不上、Pod 没找到），就不写这个文件，并在清单里说明原因。

写完后，在清单的“下一步”里提示：阻塞项都解决后，可以用 deploy-skill-gen 为这个 repo 生成部署 skill。deploy-skill-gen 和本 skill 同在 remote-ops 这个 plugin 里。

## 文件

- `scripts/probe_local.sh`：在 A 上探查本机和当前 repo。
- `scripts/probe_remote.sh`：通过 `ssh <B> 'bash -s'` 在 B 上执行，探查系统和 k3s。
- `scripts/probe_pod.sh`：在 B 上执行，探查指定 Pod 的内部。
- `references/recommended.md`：推荐基线和判断规则，生成清单前必读。
