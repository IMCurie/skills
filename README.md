# skills

我自己日常用的 Agent Skills。每个 skill 是一个遵循 [Agent Skills 规范](https://agentskills.io/specification) 的独立目录，按用途分组放在 `skills/<分组>/` 下。Claude Code、Codex、pi、dsh 都能装。

## 安装

现在有两个分组：`remote-ops`（远程部署与调试）和 `go`（Go 开发），下面的例子以 `remote-ops` 为例，装别的分组换成对应的名字。

插件方式由 Agent 自己管理，按分组装、按分组卸载；软链接方式指向你克隆下来的仓库，`git pull` 之后新开会话就生效。**每个 Agent 只选一种**，两种都装会出现两份同名 skill。

<details>
<summary><strong>Claude Code</strong>（插件）</summary>

```bash
claude plugin marketplace add IMCurie/skills
claude plugin install remote-ops@imcurie-skills
```

更新：`claude plugin marketplace update imcurie-skills`。

</details>

<details>
<summary><strong>Codex</strong>（插件）</summary>

```bash
codex plugin marketplace add IMCurie/skills
codex plugin add remote-ops@imcurie-skills
```

更新：先运行 `codex plugin marketplace upgrade imcurie-skills`，再运行一次 `codex plugin add remote-ops@imcurie-skills`。

</details>

<details>
<summary><strong>pi</strong>（pi 包）</summary>

```bash
pi install git:github.com/IMCurie/skills
```

pi 把整个仓库当作一个 pi 包，加载 `skills/` 下所有分组的 skill。更新用 `pi update`。只想装其中一组时，改用下面的软链接方式。

</details>

<details>
<summary><strong>dsh，以及其他读 <code>~/.agents/skills</code> 的 Agent</strong>（软链接）</summary>

```bash
git clone https://github.com/IMCurie/skills.git
cd skills
scripts/install.sh -a agents                  # 全部
scripts/install.sh -a agents -p remote-ops    # 只装一组
```

`~/.agents/skills/` 是 Agent Skills 的公共目录，Codex、pi、dsh 都读。链接指向克隆下来的仓库，更新时在仓库里 `git pull`。

- 不带 `-a` 时同时装到 `~/.claude/skills/`，给 Claude Code 用。
- 要装到 Agent 自己的目录，用 `-a codex`、`-a pi` 或 `-a dsh`。
- 要拷贝而不是链接（比如之后要删掉克隆的仓库），加 `--copy`。
- `--list` 查看安装状态，`--uninstall` 卸载。
- 目标位置已有同名的、不是本仓库装的 skill 时，跳过并提示，不会覆盖。

</details>

<details>
<summary><strong>其他 Agent</strong>（skills.sh，未实测）</summary>

目录结构符合 [skills.sh](https://skills.sh) 的约定，Cursor、OpenCode、Gemini CLI 等可以试试：

```bash
npx skills@latest add IMCurie/skills -a <agent>
```

这条路线还没在本仓库上跑过。

</details>

## 分组和 skill

### remote-ops：远程部署与调试

开发机编译，部署到 k3s 节点上 Pod 内由 systemd 管理的服务；节点本机有各服务共用的 MySQL。完整说明见 [skills/remote-ops/README.md](skills/remote-ops/README.md)。

- **[ops-doctor](skills/remote-ops/ops-doctor/SKILL.md)**：只读诊断开发机、repo、k3s 节点、目标 Pod 和数据库，给出“就绪 / 阻塞 / 建议 / 风险”清单，写出交接文件 `.remote-ops/target.json`。
- **[ops-skill-gen](skills/remote-ops/ops-skill-gen/SKILL.md)**：读交接文件，为 repo 生成项目专用的运维 skill `<服务名>-ops`，包括部署、回滚、看日志、调接口、查本服务的表、导 mock 数据。

第一次用时，在业务 repo 的根目录依次说：

1. “检查一下从这台机器部署到 k3s 节点的环境，ssh 别名 b。”按摘要修好阻塞项（`B1`…），再检查一次。
2. “为这个 repo 生成运维 skill。”
3. 之后直接说“部署一下”“看看最近的报错”“查一下 xx 表”。

### go：Go 开发

完整说明见 [skills/go/README.md](skills/go/README.md)。

- **[go-code-review](skills/go/go-code-review/SKILL.md)**：纯静态只读双轴审查 Go 业务代码改动（跳过 `*_test.go`），拦截运行时与并发隐患、AI 坏味道和需求偏移，并以 Go 标准库品味审视抽象、控制流与可读性。手动触发，不改代码、不跑外部命令。
- **[go-test-review](skills/go/go-test-review/SKILL.md)**：审查 Go 测试代码和 AI 改过的 Go 代码，优先拦截改期望值、削弱断言、跳过或删改测试、业务代码特判测试、放松 CI 或覆盖率配置等测试规避行为，再按 Go 官方测试规范与无需测试边界逐项检查。只报告，不改代码。

## 维护

```
.claude-plugin/marketplace.json   分组、每组包含的 skill 和版本号；Claude Code 和 Codex 都读它
skills/<分组>/README.md           这一组的使用说明
skills/<分组>/<skill>/            一个 skill：SKILL.md + scripts/ references/ assets/
scripts/install.sh                软链接或复制到各 Agent 的 skill 目录
scripts/check.py                  规范和仓库约定检查
tests/<分组>/                     测试，不随 skill 安装
CHANGELOG.md
```

**新增 skill：**

1. 建 `skills/<分组>/<name>/SKILL.md`。`name` 和目录同名，只用小写字母、数字和连字符；`description` 写清做什么、什么时候用。
2. 在 `marketplace.json` 里把它加进这个分组的 `skills`；新分组就新建一个插件条目，名字和目录名相同。
3. 运行 `python3 scripts/check.py`。用软链接安装的，再运行一次 `scripts/install.sh` 把新 skill 链进去。

**约定：**

- **每个 skill 自包含。** 单独安装就能用，不引用别的 skill 目录里的文件。几个 skill 共用的文件各放一份，登记在 `scripts/check.py` 的 `SHARED` 里，用 `--fix` 同步。
- **不依赖某一种 Agent。** 只用 bash、python3 这类通用工具，不写某个 Agent 才有的工具名；路径都相对于 skill 目录。
- **不写 Agent 指令文件。** skill 里不放 AGENTS.md / CLAUDE.md，运行时也不生成或修改它们。
- **详细内容按需加载。** SKILL.md 正文不超过 500 行，细节放进 `references/`，并在 SKILL.md 里写明什么时候去读。
- **改动记版本。** 改了某组的 skill，就把 `marketplace.json` 里这一组的 `version` 加一，并在 CHANGELOG.md 里记一笔。提交前运行 `python3 scripts/check.py`。

## 许可证

[MIT](LICENSE)
