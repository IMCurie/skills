---
name: deploy-skill-gen
description: 为当前 repo 生成或更新项目专用的 deploy skill（写到 .claude/skills/deploy-服务名），把服务部署到 B 上 k3s Pod 里由 systemd 管理的服务：A 编译 Go 或同步 Python 代码，推进容器，用 systemctl 重启，看 journald 日志，回滚。优先读取同一 plugin 中 remote-ops-audit 保存的 .claude/remote-ops/target.json，没有时自己做最小探查；生成前会验证目标确实存在，生成后自检。用户说生成部署 skill、做一个 deploy skill、更新或重新生成部署 skill、服务名路径 namespace 变了要更新部署方式等时，都应使用。
---

# 生成项目专用的 deploy skill

## 为什么要单独生成

审计只做一次，部署却要做很多次。这个 skill 把目标环境的真实值（SSH 别名、namespace、label、服务名、部署路径、架构）固化成 repo 里的一个专用 skill：`.claude/skills/deploy-<服务名>/`。之后 Agent 一听到“部署、重启、看日志、回滚”就直接用它，不用每次重新探查，也不用自己拼多层引号的命令。

生成的 skill 包含两个文件：

- `SKILL.md`：目标环境表、部署和回滚命令、部署流程、失败处理、只读排查命令、操作规则。
- `scripts/deploy.sh`：变量已填好。部署流程是：编译或打包 → 用 `kubectl exec` 流式写入容器 → 校验 sha256 → 备份旧版本 → 用 mv 原子替换 → `systemctl restart` → 检查服务是否起来 → 打印日志。

## 适用前提

- 能免密 SSH 到 B，B 上不用 sudo 就能执行 kubectl。
- 目标 Pod 存在，且容器的 PID 1 是 systemd。

不满足时生成的 skill 跑不通。这时停下来告诉用户缺了什么，并建议先跑 remote-ops-audit 拿到完整的配置清单。不要生成一个注定会失败的 skill。

## 流程

下面的 `<skill>` 指本 skill 所在的目录。

### 1. 收集目标信息

**优先读 `.claude/remote-ops/target.json`。** 这个文件由 remote-ops-audit 在审计后保存，字段如下：

| 字段 | 含义 |
|---|---|
| `SSH_HOST` | B 的 SSH 别名 |
| `NS`、`SELECTOR`、`CONTAINER` | Pod 所在的 namespace、label、容器名（单容器时为空） |
| `SERVICE` | 容器内的 systemd 服务名 |
| `LANG` | `go` 或 `py` |
| `REMOTE_BIN`、`GO_PKG` | Go：容器内二进制路径、本地 main 包路径 |
| `REMOTE_SRC`、`PY_SRC` | Python：容器内代码目录、本地源码目录 |
| `GOARCH`、`B_ARCH`、`K3S_VERSION` | 编译架构、B 的 `uname -m`、k3s 版本 |
| `PERSISTENT` | 部署目标在持久卷上为 `yes`，在容器可写层为 `no` |
| `HAS_TAR`、`HAS_SHA256SUM` | 容器里有没有这两个工具，值为 `yes` 或 `no` |
| `audited_at` | 审计日期 |

用户说目标变了时，以用户说的为准，用 `--set` 覆盖文件里的对应值。

**没有这个文件时，自己做最小探查。** 只查生成需要的值，不做完整审计：

1. 从 `~/.ssh/config` 找 B 的别名，然后测试连接：`ssh -o BatchMode=yes -o ConnectTimeout=5 <B> true`。连不上就停下来，建议先跑 remote-ops-audit。
2. 列出 Pod：`ssh <B> 'kubectl get pods -A --show-labels'`。结合 repo 的名字、Go module 名、`*.service` 文件名找到目标 Pod。不确定就问用户。
3. 探查 Pod，先不带服务名，拿到正在运行的服务和它们的 ExecStart：
   `ssh <B> "bash -s -- <ns> <pod>" < <skill>/scripts/probe_pod.sh`
4. 从 repo 读语言和入口：有 go.mod 就是 Go，用含 `package main` 的目录作为 `GO_PKG`；Python 看 pyproject.toml 或 requirements.txt。

### 2. 生成前验证

即使 target.json 是现成的，也要验证一次，因为环境可能在审计之后变过：

```bash
ssh <B> "bash -s -- <ns> <pod> <服务名> [容器名]" < <skill>/scripts/probe_pod.sh
```

Pod 名用 `ssh <B> 'kubectl -n <ns> get pods -l <SELECTOR> -o name'` 现取。要确认的几点：

- Pod 能找到。
- PID 1 是 systemd。
- 服务是 active 状态。
- `REMOTE_BIN` 或 `REMOTE_SRC` 确实出现在 ExecStart、WorkingDirectory 或相关路径里。
- 这些路径的挂载点和 `PERSISTENT` 的值一致。

和 target.json 对不上时，告诉用户哪里变了，用探查到的新值。

### 3. 生成

repo 里已经有 `.claude/skills/deploy-<服务名>/` 时，先只看差异，不写文件：

```bash
python3 <skill>/scripts/render_deploy_skill.py --repo . --from .claude/remote-ops/target.json [--set K=V ...] --diff
```

把差异给用户看，用户同意后再加 `--force` 覆盖。没有现成目录时直接生成：

```bash
python3 <skill>/scripts/render_deploy_skill.py --repo . --from .claude/remote-ops/target.json [--set K=V ...]
```

没有 target.json 时，所有值都用 `--set` 传。必填项是：

- 通用：`SSH_HOST`、`NS`、`SELECTOR`、`SERVICE`、`LANG`、`GOARCH`、`B_ARCH`、`K3S_VERSION`、`PERSISTENT`。
- Go 还要 `REMOTE_BIN`、`GO_PKG`；Python 还要 `REMOTE_SRC`、`PY_SRC`。

可选项：

- `CONTAINER`：Pod 里有多个容器时必填。
- `CHECK_CMD`：部署前在本地跑的检查命令。不填时默认用 `go vet` + `go test`，或者 `compileall` + `ruff`。repo 的 Makefile 里有 test / lint 目标时，换成对应的 make 命令更贴合项目。

脚本遇到缺少必填项，或者模板里有占位符没给值，会直接报错，不会写出半成品。生成后它会自动对 `deploy.sh` 做语法检查。

### 4. 按容器情况调整

| 情况 | 影响 | 怎么改 |
|---|---|---|
| `HAS_SHA256SUM=no` | 上传后的校验会失败 | 把生成的 `deploy.sh` 里的 `sha256sum` 换成 `md5sum`，A 和容器两边都要换；或者删掉校验那几行 |
| `HAS_TAR=no`（Python 项目） | tar 管道同步会失败 | 改成逐个文件用 `kubectl exec -i ... sh -c 'cat > 文件'` 写入 |

改了什么要告诉用户。

### 5. 自检

执行 `.claude/skills/deploy-<服务名>/scripts/deploy.sh status`。这一步只读，只会在容器里查看服务状态。它能找到 Pod 并显示服务 active，就说明 SSH、kubectl、Pod 匹配、服务名都对上了。

真正的部署（`deploy.sh go` 或 `py`）会重启线上服务，要由用户决定什么时候跑。不要在生成时顺手执行。

### 6. 收尾

1. 脚本会打印一段 CLAUDE.md 小节。询问用户后，追加到 repo 的 CLAUDE.md（或 AGENTS.md）里，不要覆盖原有内容。
2. Go 项目的编译产物在 repo 根目录的 `dist/`。`.gitignore` 里没有它的话，建议加上。
3. 建议把 `.claude/skills/deploy-<服务名>/` 提交到 git，团队成员都能用。文件里只引用 SSH 别名，不含 IP 和密钥，但每个人要在自己的 `~/.ssh/config` 里配一个同名的别名。
4. 最后告诉用户：生成了什么、自检结果如何、第一次部署用哪条命令。

## 文件

- `scripts/render_deploy_skill.py`：渲染模板。支持 `--from`、`--set`、`--diff`、`--force`。
- `scripts/probe_pod.sh`：只读探查 Pod 内部，在 B 上执行。
- `assets/deploy-skill/`：生成的 skill 的模板，包括 `SKILL.md.tmpl`（生成时去掉 .tmpl 后缀）和 `scripts/deploy.sh`。
- `assets/CLAUDE.md.tmpl`：指向生成的 skill 的 CLAUDE.md 小节模板。
