# 交接文件 `.remote-ops/target.json`

remote-ops-audit 写，deploy-skill-gen 读（`render_deploy_skill.py --from`）。两个 skill 各带一份本文件，内容相同。

## 目录
1. 位置与约定
2. 示例
3. 字段
4. status 的判定

## 1. 位置与约定

- 路径：repo 根目录下的 `.remote-ops/target.json`。旧版写在 `.claude/remote-ops/target.json`，渲染脚本仍会读取。
- 同目录下的 `audit.md` 是同一次审计的人读版清单，结构见 remote-ops-audit 的 `assets/report-template.md`。
- 只存 SSH 别名，不存 IP、用户名、密钥。每个使用者在自己的 `~/.ssh/config` 里配同名别名。
- `.remote-ops/` 记录的是某个人某一天的探查结果，建议加进 `.gitignore`。要提交到 git、团队共用的是生成出来的 deploy skill。
- 探查不到的字段不写，不要猜。没用到的语言对应的字段写空字符串。

## 2. 示例

```json
{
  "schema": 2,
  "audited_at": "2026-12-04",
  "status": "ready",
  "blockers": [],
  "SSH_HOST": "b", "B_NAME": "k3s-node-2",
  "NS": "app", "SELECTOR": "app=myapp", "CONTAINER": "",
  "SERVICE": "myapp.service", "LANG": "go",
  "REMOTE_BIN": "/usr/local/bin/myapp", "GO_PKG": "./cmd/myapp",
  "REMOTE_SRC": "", "PY_SRC": "",
  "GOARCH": "amd64", "B_ARCH": "x86_64", "K3S_VERSION": "k3s version v1.31.4+k3s1",
  "PERSISTENT": "no", "HAS_TAR": "yes", "HAS_SHA256SUM": "yes", "HAS_MD5SUM": "yes"
}
```

## 3. 字段

小写字段是元信息；大写字段会原样成为 deploy skill 模板的变量。

| 字段 | 必填 | 含义 | 审计从哪里取 |
|---|---|---|---|
| `schema` | 是 | 固定为 `2` | — |
| `audited_at` | 是 | 审计日期 `YYYY-MM-DD` | — |
| `status` | 是 | `ready` 或 `blocked`，见第 4 节 | — |
| `blockers` | 是 | 阻塞项的一句话描述，和清单里的 ⛔ 项一一对应；`ready` 时为空数组 | 清单 |
| `SSH_HOST` | 是 | B 的 SSH 别名 | probe_local 的 `hosts` / 用户提供 |
| `B_NAME` | 否 | B 给人看的名字，生成的 deploy skill 用它称呼 B | probe_remote 输出的 `hostname` 原值（例如 `k3s-node-2`），不是 SSH 别名；只有 SSH 连不上、拿不到 hostname 时才填 SSH 别名 |
| `NS`、`SELECTOR` | 是 | Pod 的 namespace 和 label selector（如 `app=myapp`） | probe_remote 的 Pod 列表 |
| `CONTAINER` | 多容器时 | 容器名；单容器写空字符串 | probe_pod 的 `container_count` |
| `SERVICE` | 是 | 容器内 systemd 服务名 | probe_pod 的运行中服务 |
| `LANG` | 是 | `go` 或 `py` | probe_local 的 Repo 段 |
| `REMOTE_BIN`、`GO_PKG` | Go 时 | 容器内二进制路径；本地 main 包路径 | ExecStart；`main_pkgs` |
| `REMOTE_SRC`、`PY_SRC` | Python 时 | 容器内代码目录；本地源码目录 | ExecStart / WorkingDirectory；repo 结构 |
| `GOARCH` | 是 | `amd64` 或 `arm64`，按容器的 `arch` 换算 | probe_pod 的 `arch` |
| `B_ARCH`、`K3S_VERSION` | 是 | B 的 `uname -m`；k3s 版本行 | probe_remote |
| `PERSISTENT` | 是 | 部署路径的挂载点是卷：`yes`；是 `/`（overlay）：`no` | probe_pod 的 `mount[...]` |
| `HAS_TAR`、`HAS_SHA256SUM`、`HAS_MD5SUM` | 是 | 容器里有没有这些工具：`yes` / `no` | probe_pod 的 `tool[...]` |

## 4. status 的判定

同时满足以下各项才写 `ready`，否则写 `blocked`，并把每个不满足的项写进 `blockers`：

- A 能用 `ssh -o BatchMode=yes <SSH_HOST> true` 免密登录 B。
- B 上的登录用户不用 sudo 就能执行 kubectl。
- 目标 Pod 已确定，`SELECTOR` 能选中它。
- Pod 的 PID 1 是 systemd，`SERVICE` 已确定且是 active。
- 第 3 节里所有必填字段都已探查到。

SSH 连不上时也要写这个文件：只写已知字段，`status` 写 `blocked`。deploy-skill-gen 读到 `blocked` 会把 `blockers` 原样告诉用户并停下，不会生成跑不通的 skill。
