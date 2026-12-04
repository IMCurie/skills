# remote-ops

在 A 机器上让 Coding Agent 替你完成这一整套工作：编译代码、替换 B 上 k3s Pod 里的服务、重启、看日志、调试。

适用环境：A 和 B 都是 Linux，在同一内网；B 运行 k3s；业务服务跑在某个 Pod 里，由容器内的 systemd 管理。

本文档用 A 指运行 Agent 的开发机，用 B 指 k3s 节点。实际使用时，Agent 提问、写清单、生成运维 skill 都会改用具体名字：开发机用它的 hostname，k3s 节点用它的 hostname 加 SSH 别名，例如“dev-01 → k3s-node-2（ssh 别名 b）”。生成的 skill 会提交给团队共用，所以里面把开发机统一称为“本机”。

两个 skill 都遵循 [Agent Skills 规范](https://agentskills.io/specification)（`SKILL.md` + `scripts/` / `references/` / `assets/`），不依赖任何一种 Agent 专有的工具。Claude Code、Codex、Cursor、Gemini CLI 等支持 skill 的 Agent 都能用。

## 包含的 skill

| skill | 作用 | 产出 |
|---|---|---|
| `remote-ops-audit` | 只读探查 A、当前 repo、B 和目标 Pod，对照推荐基线给出“就绪 / 阻塞 / 建议 / 风险”清单 | `.remote-ops/audit.md`（清单）、`.remote-ops/target.json`（交接文件） |
| `deploy-skill-gen` | 读交接文件，为当前 repo 生成项目专用的运维 skill（部署 + 排查） | `.agents/skills/<服务名>-ops/` |

两个 skill 都不会修改 AGENTS.md、CLAUDE.md 这类 Agent 指令文件。

## 两者怎么配合

```
remote-ops-audit ──写──▶ .remote-ops/target.json ──读──▶ deploy-skill-gen ──生成──▶ .agents/skills/<服务名>-ops/
   （只读探查）           status: ready | blocked          （先验证再生成）              （日常部署 / 回滚 / 看日志）
```

- 交接文件的字段和判定规则写在 `references/handoff.md`。两个 skill 各带一份，内容相同。
- `status: blocked` 时，生成器会把阻塞项原样告诉你并停下，不会生成跑不通的 skill。
- 没有交接文件时，生成器也能自己做一次最小探查，但查不出 A 和 B 上缺的配置。所以推荐先审计。

## 第一次怎么用

在 repo 根目录打开 Agent，按顺序说：

**1. 审计。** 能给多少信息就给多少，其余的 Agent 会自己探查：

```
检查一下从这台机器部署到 B 的环境。
B：192.168.1.20，登录用户 ops（或者 ssh 别名 b）
服务：myapp.service（不确定可以不写）
```

只有 B 的地址是必需的。如果 `~/.ssh/config` 里已经配了 B 的别名，连地址都不用给。按清单里的 ⛔ 阻塞项逐个修复，然后再审计一次，直到结论是 ✅。

**2. 生成。** “为这个 repo 生成部署 skill。”

**3. 日常使用。** 部署、回滚、重启，或者“看看最近的报错”“调一下 /healthz 接口”“线上是不是最新版本”，直接说就行，Agent 会使用生成的 `<服务名>-ops` skill。服务用到 k3s 节点本机上的 MySQL 时，还可以“查一下 xx 表”“导一批 mock 数据”“把测试数据重置一下”：只能写审计时确认的本服务的表，写之前自动快照。会改线上或数据库的操作（部署、回滚、重启、调写接口、导数据、重置）它会先确认。建议把 `.agents/skills/<服务名>-ops/` 提交到 git，把 `.remote-ops/` 和 `dist/` 加进 `.gitignore`。

## 安装

- **Claude（claude.ai / Claude Code）：** 作为插件上传或安装本目录。生成运维 skill 时，生成器会加上 `--link .claude/skills`，让 Claude Code 也能发现它。
- **Codex / Cursor / Gemini CLI 等：** 把 `skills/` 下的两个目录复制或软链到 `~/.agents/skills/`（用户级）或 `<repo>/.agents/skills/`（项目级）。例如：

  ```bash
  mkdir -p ~/.agents/skills
  ln -s "$PWD/skills/remote-ops-audit" "$PWD/skills/deploy-skill-gen" ~/.agents/skills/
  ```

## 前提

- **A：** Linux，装有 bash、ssh、git、python3；Go 项目还需要 Go。只支持 Linux，macOS 和 Windows 不在支持范围内（Windows 可以在 WSL2 里运行）。A 上不需要装 kubectl，它通过 ssh 在 B 上执行。
- **B：** A 能用密钥免密登录 B，B 上的登录用户不用 sudo 就能执行 kubectl。审计清单会告诉你怎么配。
- **Pod：** 容器的 PID 1 是 systemd。如果不是，审计会说明替代方案。

## 安全性

- **审计只读。** 探查脚本不在 B 上安装、修改或重启任何东西；kubeconfig、私钥、`.env` 只检查存在和权限，不读内容；git remote 的输出会去掉凭据。审计只写 A 本地 repo 里的 `.remote-ops/` 目录。
- **生成器先确认再覆盖。** 已有生成过的 skill（包括旧版的 `deploy-<服务名>`）时，先给你看差异，你同意后才覆盖。生成后只跑一次只读的 `status` 自检；真正会重启线上服务的部署，由你决定什么时候执行。
- **生成物不含敏感信息。** 生成的 skill 只引用 SSH 别名，不含 IP 和密钥。每个使用者在自己的 `~/.ssh/config` 里配一个同名的别名即可。

## 维护

`probe_pod.sh` 和 `references/handoff.md` 在两个 skill 里各有一份，这样每个 skill 单独安装也能用。修改后运行 `bash dev/check-sync.sh`，确认两份一致。
