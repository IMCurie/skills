# Go 测试质量检查清单

在完成 `SKILL.md` 的测试规避检查后，按 A–I 逐项检查 Go 测试质量。

## 目录
- A. 正确性
- B. 结构与命名
- C. 失败信息
- D. 辅助函数与资源
- E. 稳定性
- F. 依赖隔离
- G. 单测与集成测试划分
- H. 断言库
- I. 覆盖率与无需测试的边界

---

## A. 正确性

- 核实测试是否真的断言了返回值或副作用；只调用不校验的测试会推高覆盖率，却什么都没验证。
- 断言对外行为而非内部实现细节，除非内部调用顺序本身就是需求。
- 检查错误路径覆盖：非法输入、error 返回以及 `0`、空值、`nil`、最大值等边界值。
- 指出忽略 error 的写法，例如 `got, _ := f()`。
- 比较 error 使用 `errors.Is` / `errors.As`，避免比对 `err.Error()` 字符串。
- 浮点数比较应处理精度容差。
- 比较 JSON、map 等结构时，避免依赖序列化字符串的字节级一致。

## B. 结构与命名

- 文件名必须以 `_test.go` 结尾，函数签名符合 `TestXxx(t *testing.T)`、`BenchmarkXxx(b *testing.B)`、`FuzzXxx(f *testing.F)` 或 `ExampleXxx()`。像 `order_test2.go`、`order_test_v2.go` 这类不以 `_test.go` 结尾的文件不会被 `go test` 执行，归为**必须修改**。
- 测试文件名应语义清晰并与被测文件对应，命名不当归为**建议修改**并给出新文件名：
  - 默认一一对应：`order.go` → `order_test.go`，`order_service.go` → `order_service_test.go`。仅针对需要单测的文件，不必为纯声明文件硬建 `types_test.go`。
  - 避免无意义短名、缩写或编号：`a_test.go`、`t_test.go`、`test1_test.go`、`ord_svc_test.go`。
  - 避免体现修改过程而非内容的名称：`new_test.go`、`tmp_test.go`、`fix_test.go`、`order_new_test.go`、`order_v2_test.go`、`order_fixed_test.go`。这类文件通常应合并回原 `order_test.go`。
  - 测试较多需要拆分时，保留被测文件前缀并按功能或类型命名：`order_cancel_test.go`、`order_integration_test.go`、`order_bench_test.go`、`order_fuzz_test.go`。
  - 同包内统一小写下划线风格，避免混用 `orderService_test.go` 与 `order_service_test.go`。
  - 避免过度拆碎成大量极小文件，也避免把全包测试塞进 `all_test.go` 或 `main_test.go`；`main_test.go` 只放 `TestMain`。
- 测试函数命名应反映测试对象与场景：`TestFunc`、`TestType_Method`、`TestFunc_Scenario`。
- 多组相似用例存在复制粘贴时，建议改为表驱动测试配合 `t.Run`。
- 表驱动测试中若充斥大量 `if tt.wantErr { ... } else { ... }` 导致分支逻辑迥异，建议拆分为独立测试函数。
- 子测试名应有业务语义，避免使用 `case 0`、`case 1` 等下标。
- 仅测导出 API 时优先使用黑盒包 `package foo_test`，需要访问未导出符号时再用 `package foo`。

## C. 失败信息

- 采用 `Func(input) = got, want want` 格式，先实际值后期望值，附带函数名和输入：
  - 好：`t.Errorf("Parse(%q) = %v, want %v", in, got, want)`
  - 差：`t.Error("结果不对")`、`t.Errorf("got %v, want %v", got, want)`
- 复杂结构使用 `cmp.Diff(want, got)` 并标明方向，例如 `(-want +got)`。
- 区分 `t.Fatal` 与 `t.Error`：后续步骤依赖当前结果如初始化或解引用非空指针时用 `Fatal`，互相独立的断言用 `Error` 以便一次暴露全部失败。
- 子 goroutine 中严禁调用 `t.Fatal` / `t.FailNow`，否则无法按预期终止测试。

## D. 辅助函数与资源

- 测试辅助函数首行调用 `t.Helper()`。
- 临时目录用 `t.TempDir()`，清理逻辑用 `t.Cleanup()`，环境变量用 `t.Setenv()`。
- 测试夹具数据放在 `testdata/`，大段期望输出可用 golden file。
- 修改全局变量、单例或包级状态的测试必须在结束时恢复原状。

## E. 稳定性

- 用 channel、`sync.WaitGroup`、带超时的轮询或注入可控时钟替代 `time.Sleep`。
- 测试应彼此独立、不依赖执行顺序，单测可经 `go test -run '^TestX$'` 单独跑通。
- 避免依赖 map 遍历顺序、当前系统时间或未固定 seed 的随机数。
- 调用 `t.Parallel()` 的测试之间不得共享可变状态，且不可与 `t.Setenv` 混用。
- 并发相关测试需通过 `-race` 检测。

## F. 依赖隔离

- 单元测试不直连真实数据库、网络或第三方服务，通过接口注入并替换为 fake / stub / mock。
- 简单接口优先手写 fake；接口复杂或交互繁多时再用 gomock、mockery。
- mock 期望保持适度宽松，避免与内部实现细节强耦合导致重构即碎。
- HTTP 相关测试使用 `net/http/httptest`。

## G. 单测与集成测试划分

- 依赖外部环境的测试应通过 `//go:build integration`、`testing.Short()` 或独立目录隔离，保证默认 `go test ./...` 无需外部环境即可通过。
- 带 build tag 的文件，tag 放在第一行，后空一行再写 `package`。

## H. 断言库

- Go 官方倾向标准库配合 `if` 和 `t.Errorf`，避免自造断言 DSL。
- 若项目已采用 testify 等断言库，沿用项目现有风格，重点核查用法：`require` 用于阻断后续步骤的前置校验，`assert` 用于独立校验；检查 `assert.Equal(t, expected, actual)` 参数顺序是否写反。
- 同一项目混用多种断言风格时作为建议提出。

## I. 覆盖率与无需测试的边界

- 关注本次改动中**有业务逻辑和错误分支的代码**是否被覆盖，而非盲目追求 100% 覆盖率；高覆盖率本身不代表测试有效，需结合 A 节与区分力检验判断断言质量。
- 以下文件与代码通常不需要单独写单测，审查时不催补测试，也不计为覆盖率缺失：
  - **纯声明文件**：只含 struct、interface、类型别名、常量或哨兵 error 定义、无业务逻辑的 `types.go`、`models.go`、`const.go`、`errors.go`、`doc.go`，类型安全已由 Go 编译器保证。
  - **工具生成代码**：文件头带 `// Code generated ... DO NOT EDIT.` 标记的产物，如 `*.pb.go`、`*_gen.go`、`wire_gen.go`、`mock_*.go`、sqlc 与 OpenAPI 生成代码。
  - **薄入口与依赖组装**：只做配置加载、依赖注入、调用 `run()` 与 `os.Exit` 的 `cmd/*/main.go`，核心逻辑应放在业务包中做单测，入口交给集成或冒烟测试。
  - **无逻辑样板与外部能力**：纯字段读写的 getter/setter、无转换的简单透传封装，以及标准库或第三方库自身的行为。
- **例外与核查**：按内容而非仅凭文件名判断。一旦上述文件中出现非平凡逻辑，仍须测试：
  - `types.go` / `models.go` 含自定义 `MarshalJSON`/`UnmarshalJSON`、`Scan`/`Value`、`Validate()`、状态流转方法，或外部接口强依赖的序列化 tag 契约；这类用例可归入对应行为测试，不必单独建 `types_test.go`。
  - `errors.go` 含自定义 `Is`、`As`、`Unwrap` 或复杂格式化逻辑。
  - `main.go` 混入业务逻辑或复杂参数解析，应建议拆出后再测。
- **清理凑数测试**：若 PR 为追覆盖率或强凑一一对应，对纯声明 struct、平凡 getter/setter、生成代码或标准库行为写了空洞测试，归为**建议修改**，提示删除此类高维护成本、无检错价值的测试。

## 参考

- Go Code Review Comments：https://go.dev/wiki/CodeReviewComments
- Go Test Comments：https://go.dev/wiki/TestComments
- TableDrivenTests：https://go.dev/wiki/TableDrivenTests
- testing 包文档：https://pkg.go.dev/testing
- Google Go Style Guide：https://google.github.io/styleguide/go/
- Google Testing Blog – Code Coverage Best Practices：https://testing.googleblog.com/2020/08/code-coverage-best-practices.html
