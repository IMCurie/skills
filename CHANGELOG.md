# Changelog

按分组记录。版本号和 `.claude-plugin/marketplace.json` 里的 `version` 一致。

## 仓库

### 2026-12-04（准备公开发布）

- 插件市场名由 `personal-skills` 改为 `imcurie-skills`。已按旧名安装的，删掉旧市场后重新添加。
- README 的安装命令改为从 GitHub（`IMCurie/skills`）安装，不再用本地路径。
- 新增 MIT LICENSE。

### 2026-12-04

- 仓库从 `deploy` 改名为 `skills`，作为个人 skill 合集，remote-ops 成为其中一个分组。
- `.claude-plugin/marketplace.json` 定义分组和版本号，Claude Code 和 Codex 都从它安装。
- 新增 `scripts/install.sh`（装到 Claude Code、Codex、pi、dsh）、`scripts/check.py`（规范检查和共享文件同步）。
- 参考 mattpocock/skills：skill 按分组放在 `skills/<分组>/<skill>/`，每组一个 README；README 按 Agent 分别给出安装方式。
- 安装方式实测：Claude Code 和 Codex 的本地插件市场、`pi install` 本地路径、`install.sh` 软链接（dsh 等）。
- remote-ops 的使用说明移到 `skills/remote-ops/README.md`，端到端测试移到 `tests/remote-ops/e2e/`。

## remote-ops

### 0.8.0（2026-12-06）

诊断输出改为分级、可扫读的格式。已生成的运维 skill 重新生成后才会带上“已知风险”一节。

- 诊断清单与摘要重写（`ops-doctor/assets/report-template.md`）：
  - 分为阻塞 / 风险 / 建议三级，用三个判定问题归类；不需要动作的事实不再单独成条，写进“环境现状”表。
  - 检查结果改为 doctor 块，每个范围一行，用 `[✓] [!] [✗] [?] [–]` 标状态，只有出问题的范围才引用条目。
  - 条目编号为 `B1` / `R1` / `S1`；阻塞和风险固定写影响、证据、修复、验证四个字段，每个一行。
  - 删掉“修复：无”、生效值已符合期望、只记录在案、与 repo 语言无关、修复指向不存在功能的条目。
  - 摘要不超过 20 行；交接节只写 status 和未填字段，不再逐字段复述 target.json。
- `recommended.md` 第 5 节判断规则拆成部署链路和数据库两张表，新增“级别”列，修正此前“数据库问题一律记为建议”与“账号失效列为风险”的矛盾。新增“多个 unit 共用代码目录”“表被启动脚本同步到网关”两条风险规则，说明 `ControlPersist 10m` 与 `600` 等价、不必报。
- 交接文件新增 `risks` 数组，`blockers` 与 `risks` 每项写“编号 标题”。
- `ops-skill-gen` 把 `risks` 写进生成 skill 的“已知风险”一节，部署回复的“提醒”行会带上相关项；交付回复改为结论 + 自检状态行 + “怎么用” + “还没处理”，`blocked` 时有固定的“未生成”格式。
- e2e `grade.py` 按新章节检查清单结构。

### 0.7.0（2026-12-05）

生成的运维 skill 改了部署方式，已生成的需要重新生成才会生效。

- 直接调用 `<服务名>-ops`、不说明其他意图时，默认部署当前分支：已提交、未提交和未跟踪的改动一起部署。
- `deploy.sh <go|py> <分支>` 部署指定分支的最新提交：原地切到该分支（只改写两个分支间不同的文件，Go 增量编译缓存照常命中），部署结束后（含失败）切回原分支。要求工作区没有未提交的改动，否则拒绝执行；本地没有该分支时取 `origin/<分支>`。
- 部署前不再先跑 `CHECK_CMD`，只在用户要求本地检查时运行。部署、回滚、重启在用户要求后直接执行，不再二次确认；调写接口和数据库写操作仍会先确认。
- Python 只推送 `PY_SRC` 下 git 跟踪的文件和未被忽略的新文件，`.env`、日志等被忽略的文件不再推进容器。
- 版本标记新增分支名，`deploy.sh version` 会显示分支。
- 防覆盖检查：自己部署过的版本（包括切分支之前部署的）可以直接覆盖；判断是否为祖先时，对照的是这次要部署的提交。

### 0.6.0（2026-12-05）

- 本机工具基线按提效重排为三档（`ops-doctor/references/recommended.md` 第 2 节）：
  - 必需：ssh、bash、git、python3；Go 项目另需 go 和 sha256sum（容器只有 md5sum 时为 md5sum），Python 项目另需 tar。缺任何一项都记为阻塞，交接文件 `status` 写 `blocked`；`ops-skill-gen` 生成前也会复查。
  - 提效建议：golangci-lint、ruff、uv、rg。SSH 连接复用（`ControlMaster`）是收益最大的一项，未配置时排在建议项首位。
  - 不推荐：kubectl、jq、curl、docker、rsync、dlv 等。
- 生成的 Go `CHECK_CMD` 默认在 `go vet` 之后运行 golangci-lint，本机没装则跳过。repo 没有 `.golangci` 配置时只报相对 HEAD 新增的问题。已生成的 skill 需重新生成才能用上。
- `probe_local.sh`：
  - 列出 `~/.ssh/config` 的全部别名（最多 50 个，附总数），只对用户指定的节点执行 `ssh -G`。新增 `--ssh-only <SSH_HOST>`，并会标出 config 中没有的别名。
  - 按登录 shell 模拟非交互环境：zsh 用 `zsh -c`，bash 用 `bash -lc`；此前只检查 zsh。
  - 工具列表随基线调整，新增 `golangci_config` 检测，`kubectl version --client` 不再依赖 `timeout`。

### 0.5.1（2026-12-05）

- k3s 节点（B）的 SSH 地址改为只能由用户指定：`ops-doctor` 和 `ops-skill-gen` 不再从 `~/.ssh/config` 推断，因为分不清其中哪台是节点。用户未指明时，有提问工具（如 Claude Code 的 `AskUserQuestion`）就用工具问，把 config 中的别名列为选项；没有就在回复中提问并结束本轮，得到回答前不继续。
- `ops-doctor` 的"需要用户提供的信息"只保留 B 的 SSH 地址；Pod、服务、容器、入口、库名和表均靠探查获得，仅在有多个候选或匹配不上时才问。
- 交接文件 `SSH_HOST` 的来源改为"用户指定"；README 同步更新。

### 0.5.0（2026-12-05）

- 不再兼容旧版：`ops-skill-gen` 不再迁移 0.2.0 及以前生成的 `deploy-<服务名>` skill，也不再读取旧交接路径 `.claude/remote-ops/target.json`；交接文件只认 `.remote-ops/target.json`。仍留有旧版 `deploy-<服务名>` 的 repo，需手动删除，避免和 `<服务名>-ops` 同时被触发。
- 交接文件缺少 `status` 字段时不再按 `ready` 处理，改为报错并提示重新运行 `ops-doctor`。
- `ops-doctor` 的本机探查只识别 `*-ops` skill 和 `.remote-ops/target.json`。
- `ops-skill-gen/SKILL.md` 修正第 3 步：`--diff` 对比的是生成目录（默认 `.agents/skills/<服务名>-ops`），不涉及 `--link` 位置。

### 0.4.2（2026-12-05）

- 精简 `ops-skill-gen/SKILL.md`：压缩 frontmatter `description` 常驻长度并补齐数据库变更触发分支，移除冗余的生成物结构说明、否定提示与进度清单，锐化 `references/handoff.md` 读取条件，合并第 3 步旧版迁移与第 4 步只读自检护栏。

### 0.4.1（2026-12-05）

- 润色 `ops-doctor`、`ops-skill-gen` 及其参考文档、生成模板的表述，去除大量括号插话、冗余文件索引与 `A`/`B` 内部代称。
- 收紧 `ops-skill-gen` 的 frontmatter `description` 边界，避免与生成的 `<服务名>-ops` 抢触发。
- `ops-doctor` 诊断清单与规则正文去掉 `✅ / ⛔ / ⚠️ / ❔` emoji，统一改为纯中文状态标签 `[就绪]`、`[阻塞]`、`[建议]`、`[未探查]`。

### 0.4.0（2026-12-04）

- `remote-ops-doctor` 改名为 `ops-doctor`，和 `ops-skill-gen` 对齐；交接目录 `.remote-ops/` 不变。
- 已生成的 `<服务名>-ops` skill 里提示的还是旧名，用 `ops-skill-gen --force` 重新生成即可更新。

### 0.3.1（2026-12-04）

- 两个 skill 的 frontmatter 加上 `compatibility`，写明对开发机和 k3s 节点的要求（Linux、bash、ssh、git、python3、免 sudo 的 kubectl）。
- skill 移到 `skills/remote-ops/` 下，内容不变。

### 0.3.0（2026-12-04）

- 生成的 skill 由 `deploy-<服务名>` 改为 `<服务名>-ops`，部署、排查、数据库合在一起。用旧版生成器生成的目录在 `--force` 时自动迁移，手写的同名目录不动。
- 两个 skill 改名：`remote-ops-audit` → `remote-ops-doctor`，`deploy-skill-gen` → `ops-skill-gen`。
- `deploy.sh` 新增 `api`（调服务的 HTTP 接口）、`POD=`（只操作一个 Pod）。
- 版本标记带改动指纹、部署人和时间；线上是别人部署的未提交版本时，要 `OVERWRITE=1` 才覆盖。
- 数据库：诊断时找出本服务在共用 MySQL（5.7 / 8.0）里的表；`db` 只读查询，`db-mock` / `db-reset` / `db-restore` 只能写本服务的表，写之前自动快照。
- 端到端测试：pi 和 dsh（DeepSeek V4.1 Flash）R1–R10 全部通过，见 `tests/remote-ops/e2e/RESULTS.md`。

### 0.2.0

- 两个 skill 遵循 Agent Skills 规范，不依赖 Claude 专有工具；不输出 AGENTS.md / CLAUDE.md。
- 交接文件 `.remote-ops/target.json`（schema 2，ready / blocked）和诊断清单模板。
- 只支持 Linux；对用户的输出用具体主机名，不用 A / B。

### 0.1.0

- 初始版本。

## go

### 4.2.3（2026-12-08）

- `go-code-review` 新增「日志与可观测性」检查项，拦截入口边界、异步任务、外部依赖失败、重试/降级/跳过分支及关键状态流转缺少结构化定位日志的“黑盒运行”，并与轴 1 的底层不重复打日志规则明确分工。

### 4.2.2（2026-12-08）

- 将 `go-code-review` 的 28 行双轴表格并回 `SKILL.md`（61 行单文件），删除 `references/checklist.md` 并去除流程与两轴摘要重复，与 `go-test-review`（65 行单文件）保持对称。

### 4.2.1（2026-12-08）

- `go-code-review` 实测调优（`pi` / `dsh` 8 组全量盲测 + 8 组 A/B 对照）：
  - `SKILL.md` 第 1 步改为先过滤排除 `*_test.go` 与生成代码后再展开 diff，修复测试与生成文件漏进报告的问题；输出模板补齐顶层骨架（`### 结论` → `---` → `#### 轴标题`）并改为按条控长 + 合并同类项（同步更新 `go-test-review/SKILL.md`）。
  - `references/checklist.md` 新增死代码与重构残留、重构后过时注释与变更日记注释检查，并从 95 行（5.6 KB）压实为 28 行（1.9 KB）高密度表格，减少注意力稀释、提升 `pi`/`dsh` 细项命中率。

### 4.2.0（2026-12-08）

- 新增 `go-code-review`（手动触发 `disable-model-invocation: true`）：纯静态只读双轴审查 Go 业务代码改动，跳过 `*_test.go` 与生成代码，与 `go-test-review` 职责分离。
  - `SKILL.md` 定义只读纯静态边界、上下文通读流程、双轴判定级别与双轴卡片式报告格式。
  - `references/checklist.md` 提供「正确性、运行时风险与需求边界」与「Go 设计与品味（标准库参照、文件布局与声明顺序、AI 坏味道拦截）」两轴检查清单。
- 统一 `go-code-review` 与 `go-test-review` 的报告输出为双轴卡片格式（结论 + 分隔线 + 每条独立标题/位置引用块/问题/改法）。

### 4.1.0（2026-12-05）

- 将 A–I 常规 Go 测试规范下沉到 `references/checklist.md` 做渐进式披露，`SKILL.md` 聚焦流程、测试规避检查与输出格式。
- 新增无需测试的边界规范：不催补纯声明文件（如 `types.go`、`models.go`、`doc.go`）、工具生成代码和薄 `main.go` 入口的单测，并指出凑覆盖率的空洞测试。
- 精炼 frontmatter `description` 与正文表述，统一锚定词为“测试规避”，去掉大量括号与说教句式。

### 4.0.0（2026-12-04）

- 加入 `go-test-review`（原先单独维护的第 4 版，内容未改）：review Go 测试代码，重点发现为了让测试通过而改代码的行为。
