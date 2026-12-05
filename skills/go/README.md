# go：Go 开发

Go 项目日常开发用的 skill。安装方式见[仓库 README](../../README.md#安装)，分组名是 `go`。

## go-test-review

审查 Go 测试代码和 AI 改过的 Go 代码。优先拦截“测试规避”行为：改期望值迁就实现、削弱断言、跳过 / 删除 / 改名测试、在业务代码里针对测试输入写特判、放松 CI 或覆盖率配置。其余质量检查依据 Go 官方 Code Review Comments、Test Comments、TableDrivenTests 和 Google Go Style Guide，并区分无需单测的边界（如纯声明的 `types.go`、工具生成代码、薄 `main.go` 入口）。

适合在这些时候用：

- review 一个改了 `_test.go` 的 PR、diff 或还没提交的改动。
- AI 说“测试已经修好了”之后，让另一个会话检查一遍（写代码的会话自查容易放过问题）。
- “检查一下测试”“review 单测”“看看有没有为了通过测试改代码”。

它只报告、不改代码，也不会切换分支或 stash 工作区。能跑 Go 时会跑 `go vet`、`go test -race -cover`，并在临时 worktree 里确认新测试在改动前会失败。
