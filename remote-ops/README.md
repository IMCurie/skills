# remote-ops

在 A 机器上，让 Agent 替 B 完成这一整套工作：编译代码、替换 B 上 k3s Pod 里的服务、重启、看日志、调试。

适用的环境是：A 和 B 在同一内网；B 上运行 k3s；业务服务跑在某个 Pod 里，由容器内的 systemd 管理。

## 包含的 skill

| skill | 作用 | 什么时候会用到 |
|---|---|---|
| `remote-ops-audit` | 只读探查 A 本机、当前 repo、B 和目标 Pod，对照推荐基线输出“已就绪 / 缺失 / 风险”清单，并把目标信息保存到 `.claude/remote-ops/target.json` | “检查一下 A 到 B 的部署环境”“A 上要装什么”“给个配置清单” |
| `deploy-skill-gen` | 根据 `target.json`（没有时自己做最小探查）为当前 repo 生成项目专用的 deploy skill：`.claude/skills/deploy-<服务名>/` | “给这个 repo 生成部署 skill”“服务路径变了，更新一下部署 skill” |

## 推荐的使用顺序

1. **审计。** 在 repo 目录里说“检查一下 A 到 B 的部署环境”，然后按清单补齐缺失的项：SSH 免密登录、B 上 kubectl 免 sudo、zsh 环境变量等。
2. **生成。** 说“给这个 repo 生成部署 skill”。repo 里会多出 `.claude/skills/deploy-<服务名>/`，里面有填好真实值的 `scripts/deploy.sh`。
3. **日常使用。** 部署、重启、看日志、回滚都交给生成的 deploy skill。建议把它提交到 git，团队成员都能用。

## 前提

- **A：** 需要 bash、ssh、git、python3；Go 项目还需要 Go。kubectl 不用装，它通过 ssh 在 B 上执行。
- **B：** A 能用密钥免密登录 B，B 上的登录用户不用 sudo 就能执行 kubectl。审计清单会告诉你怎么配。
- **Pod：** 容器的 PID 1 是 systemd。如果不是，审计会说明替代方案。

## 安全性

- **审计只读。** 探查脚本不在 B 上安装、修改或重启任何东西；不读取 kubeconfig、私钥、.env 的内容；输出 git remote 时会去掉其中的凭据。审计唯一会写的文件是 A 本地 repo 里的 `.claude/remote-ops/target.json`。
- **生成器会先确认。** repo 里已有 deploy skill 时，生成器先给你看差异，你同意后才覆盖。生成后只跑一次只读的 `status` 自检；真正会重启线上服务的部署，由你决定什么时候执行。
- **生成的文件不含敏感信息。** 生成的 deploy skill 只引用 SSH 别名，不含 IP 和密钥。每个使用者需要在自己的 `~/.ssh/config` 里配一个同名的别名。
