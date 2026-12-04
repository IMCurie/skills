# skills

个人 Agent Skills 仓库。每个 skill 是 `skills/` 下的一个独立目录，遵循 [Agent Skills 规范](https://agentskills.io/specification)，Claude Code、Codex、pi、dsh 等 Coding Agent 都能用。

## 目录

| 分组 | skill | 作用 | 说明 |
|---|---|---|---|
| remote-ops | [`remote-ops-doctor`](skills/remote-ops-doctor/SKILL.md) | 只读诊断“开发机 → k3s 节点上 Pod 内 systemd 服务”这条部署链路（含节点上的共用 MySQL），给出配置清单和交接文件 | [docs/remote-ops.md](docs/remote-ops.md) |
| remote-ops | [`ops-skill-gen`](skills/ops-skill-gen/SKILL.md) | 为当前 repo 生成项目专用的运维 skill `<服务名>-ops`：部署、回滚、看日志、调接口、查库、导 mock 数据 | 同上 |

分组只用来一起安装和打包，定义在 `.claude-plugin/marketplace.json`。每个 skill 都能单独安装。

## 安装

先把仓库放到一个固定位置，下面的命令都在仓库根目录执行。三种方式选一种；同一个 Agent 用两种方式装了同一个 skill 时，会读到两份。

### 1. 软链接到各 Agent 的 skill 目录（推荐）

```bash
scripts/install.sh                  # 全部 skill
scripts/install.sh -p remote-ops    # 只装一个分组
scripts/install.sh --list           # 查看安装状态
scripts/install.sh --uninstall      # 卸载（只删本仓库装的）
```

默认装到两处，覆盖常用的 Agent：

| 目录 | 哪些 Agent 读 |
|---|---|
| `~/.agents/skills/` | Codex、pi、dsh，以及其他遵循规范的 Agent |
| `~/.claude/skills/` | Claude Code（它不读 `~/.agents/skills/`） |

装的是软链接，`git pull` 或改完文件后不用重装，新开的会话直接生效。要装到 Agent 自己的目录（`~/.codex/skills`、`~/.pi/agent/skills`、`~/.dsh/skills`），用 `-a codex,pi,dsh`。要拷到不能访问本仓库的机器上，用 `--copy`。目标位置已有同名的、不是本仓库装的 skill 时，脚本会跳过它并提示，不会覆盖。

### 2. Claude Code 插件

```bash
claude plugin marketplace add "$PWD"
claude plugin install remote-ops@personal-skills
```

按分组安装，`claude plugin update` 可以更新。只用 Claude Code、并且想按分组开关时选这种。

### 3. claude.ai 上传

```bash
python3 scripts/build.py
```

- `dist/<分组>-<版本>.zip`：插件包，在 claude.ai 上传插件。
- `dist/skills/<skill>.zip`：单个 skill，在 claude.ai 上传 skill。

## 仓库结构

```
.claude-plugin/marketplace.json   分组和版本号（Claude Code 插件市场的格式）
skills/<name>/                    一个 skill：SKILL.md + scripts/ references/ assets/
docs/                             各分组的使用说明（给人看，不随 skill 安装）
scripts/install.sh                安装到各 Agent
scripts/check.py                  规范和仓库约定检查
scripts/build.py                  打包到 dist/
tests/<分组>/                     测试（不随 skill 安装）
CHANGELOG.md                      各分组的版本记录
```

## 新增一个 skill

1. 建 `skills/<name>/SKILL.md`。`name` 和目录同名，只用小写字母、数字和连字符；`description` 写清做什么、什么时候用。
2. 在 `.claude-plugin/marketplace.json` 里把它加进一个分组的 `skills`，或者新建一个分组。
3. 运行 `python3 scripts/check.py`，再运行 `scripts/install.sh <name>`。

## 约定

- **每个 skill 自包含。** 单独安装就能用，不引用其他 skill 目录里的文件。几个 skill 都要用的文件各放一份，在 `scripts/check.py` 的 `SHARED` 里登记，`--fix` 负责同步。
- **不依赖某一种 Agent。** 用 bash、python3 等通用工具，不写只有某个 Agent 才有的工具名。路径都相对于 skill 目录。
- **不写 Agent 指令文件。** skill 里不放 AGENTS.md / CLAUDE.md，skill 运行时也不生成或修改它们。
- **详细内容按需加载。** SKILL.md 正文控制在 500 行以内，细节放进 `references/`，SKILL.md 里写明什么时候去读。
- **改动要记版本。** 改了某个分组的 skill，就把 `marketplace.json` 里这个分组的 `version` 加一，并在 CHANGELOG.md 里记一笔。提交前运行 `python3 scripts/check.py`。
