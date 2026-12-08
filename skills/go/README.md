# go：Go 开发

Go 项目日常开发用的 skill。安装方式见[仓库 README](../../README.md#安装)，分组名是 `go`。

两个审查 skill 均设为手动触发（`disable-model-invocation: true`），职责分离、互补使用：`go-code-review` 看业务代码，`go-test-review` 看测试与测试规避。

## go-code-review

纯静态、只读双轴审查 Go 业务代码改动（跳过 `*_test.go` 与工具生成代码，不执行 `go build` / `go test` / linter 等外部命令）。

- **轴 1：正确性、运行时风险与需求边界** — 拦截并发与 goroutine 泄漏、context/超时与资源关闭缺陷、错误语义与 AI 吞错/静默降级、边界与容器陷阱，以及无依据的范围蔓延。
- **轴 2：Go 设计与品味** — 以 Go 标准库（`io`、`net/http`、`context`、`sync`、`slog`）和成熟 Go 工程为参照，审视主路径贴左的线性控制流、消费方小接口、零值可用性、所有权清晰度、命名与错误链品味，拦截 AI 过度抽象、空洞透传层和脱离项目既有模式的写法。

适合在这些时候用：

- 合并前 review Go 业务代码 PR、分支 diff 或指定文件/目录。
- AI 刚写完业务实现后，换一个干净会话按 Go 标准库品味和运行时隐患做静态把关。

## go-test-review

审查 Go 测试代码和 AI 改过的 Go 代码。优先拦截“测试规避”行为：改期望值迁就实现、削弱断言、跳过 / 删除 / 改名测试、在业务代码里针对测试输入写特判、放松 CI 或覆盖率配置。其余质量检查依据 Go 官方 Code Review Comments、Test Comments、TableDrivenTests 和 Google Go Style Guide，并区分无需单测的边界（如纯声明的 `types.go`、工具生成代码、薄 `main.go` 入口）。

适合在这些时候用：

- review 一个改了 `_test.go` 的 PR、diff 或还没提交的改动。
- AI 说“测试已经修好了”之后，让另一个会话检查一遍（写代码的会话自查容易放过问题）。
- “检查一下测试”“review 单测”“看看有没有为了通过测试改代码”。

它只报告、不改代码，也不会切换分支或 stash 工作区。能跑 Go 时会跑 `go vet`、`go test -race -cover`，并在临时 worktree 里确认新测试在改动前会失败。
