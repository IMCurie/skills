---
name: "go-test-review"
description: "Review Go test code and AI-made Go changes, and catch changes that game tests (edited expected values, weakened assertions, skipped/deleted/renamed tests, special-cased production code, loosened CI or coverage settings). Use this whenever reviewing a Go PR, diff or working tree that touches _test.go files, whenever an AI agent says it fixed failing Go tests, or when the user asks to 检查测试、review 单测、看看有没有为了通过测试改代码 — even if they don't say \"review\"."
---

# Go 测试代码 Review

用来 review Go 的测试代码，可以是单个 `_test.go` 文件、一个 PR、一段 diff，或者仓库里还没提交的改动。依据是 Go 官方的 Code Review Comments、Test Comments、TableDrivenTests，以及 Google Go Style Guide。

**这个 skill 主要给 AI 使用，最重要的任务是发现"为了让测试通过而改代码"的行为**：改测试去迁就有 bug 的实现、削弱断言、跳过或删除测试，或者在业务代码里针对测试输入写特殊逻辑。这类问题会让测试失去发现 bug 的能力，而且很难从"测试全绿"里看出来，所以优先级高于下面所有风格类问题。

回复使用用户提问时的语言。

## 基本原则

- **测试是需求的表达**。测试失败时，先怀疑业务代码，而不是测试。
- **修改已有测试的期望值、删除或跳过测试，需要有来自需求的理由**（需求变了、issue 里写明了、测试本身有明确的错误）。"代码现在就是返回这个值"不算理由，因为这恰好是作弊时最常见的说法。
- **需求从哪里找**：用户交给 AI 的原始任务描述、PR 描述、issue、commit message、函数的文档注释。都找不到时，在报告里明确写"没有可对照的需求"，而不是默认改动合理。
- **无法判断时不放行**。把它列为"需要人工确认"，写清楚改了什么、为什么可疑。让人多看一眼的代价，远小于让一个失效的测试混进主干。
- **最好由没有参与写代码的 agent 或会话来执行 review**。写代码的一方已经相信自己的改动是对的，自己审自己很容易放过问题。如果只能自查，就把自己当作第一次看到这份 diff 的人。
- **review 只报告，不动手**。不要为了让测试通过去改测试或业务代码，也不要切换分支、stash 或 reset 工作区（会弄丢未提交的改动）。如果用户要求修复，修的是业务代码；如果认为是测试写错了，先说明理由，等人确认后再改。

## 步骤

1. **确定范围，拿到完整改动**。不能只看 `_test.go`：业务代码、CI 配置、Makefile、`.golangci.yml`、覆盖率阈值、`go.mod` 的改动也要看，因为绕开测试的手段经常藏在这些地方。

   AI 刚改完的代码通常**还没提交**，所以不能只看已提交的 diff：
   ```bash
   git status --short                                  # 先看全貌：已修改、已删除、未跟踪的文件
   base=$(git merge-base HEAD origin/main 2>/dev/null || git merge-base HEAD main)   # 按仓库实际的主分支名调整
   git diff "$base" --stat -M                          # base 到工作区的全部改动，-M 显示重命名
   git diff "$base" -- '*_test.go'                     # 只看测试的改动
   git diff "$base" -- . ':(exclude)*_test.go'         # 只看非测试的改动
   git ls-files --others --exclude-standard            # 未跟踪的新文件，git diff 里看不到，要单独读
   git log --oneline -p "$base"..HEAD                  # 已提交部分的改动顺序
   ```
   - 用户已经给了 base（分支名、commit）就用用户给的；没有 git、只给了一段 diff 或几个文件，就基于给出的内容 review，并说明看不到完整上下文。
   - 改动顺序值得看：如果先改了业务代码、测试挂了，接着又改了测试的期望值，这是重点怀疑对象。
   - 只 review 范围内的内容，范围外的问题最多顺带提一句。

2. **扫一遍可疑模式**。命中不等于有问题，但每一处都要看清楚原因：
   ```bash
   # 新增的跳过、环境判断、屏蔽手段
   git diff "$base" | grep -nE '^\+.*(t\.Skip|SkipNow|testing\.Short|testing\.Testing\(\)|flag\.Lookup\("test\.|//go:build|nolint|recover\(\)|os\.Getenv)'
   # 被删掉的断言和测试函数
   git diff "$base" | grep -nE '^-.*(t\.Error|t\.Fatal|assert\.|require\.|func (Test|Fuzz|Benchmark))'
   # 被删除或改名的测试文件，以及名字不以 _test.go 结尾的"测试文件"
   git diff "$base" --name-status -M | grep -E '_test'
   ```
   未跟踪的新文件不会出现在 `git diff` 里，要直接打开读。

3. **能跑就先跑**（有 Go 环境和代码时）：
   - `go vet ./...`
   - `go test -race -cover ./<相关包>/...`
   - `go test -coverprofile=c.out ./<相关包>/... && go tool cover -func=c.out`，重点看**这次改动的函数**有没有被覆盖，而不是只看总数。
   - 有集成测试 tag 的，说明跑没跑带 tag 的测试。
   - **确认新测试在改动前会失败**（可行时）。改动前后都能通过的"新测试"，很可能什么都没验证。用独立目录做，不要动当前工作区：
     ```bash
     git worktree add /tmp/base-check "$base"
     cp <新增或修改的测试文件> /tmp/base-check/<相同路径>
     (cd /tmp/base-check && go test ./<相关包>/... -run '<新测试名>')
     git worktree remove --force /tmp/base-check
     ```
     测试依赖新增的函数、在 base 上编译不过，也算"改动前会失败"。
   - **检验测试有没有区分力**（改动涉及边界或核心逻辑时）：在临时副本里把实现故意改错一处，比如 `>=` 改成 `>`、按字符改成按字节、删掉一个校验分支，再跑测试。测试仍然全过，说明缺了能区分这两种实现的用例，把缺的用例写进报告。覆盖率 100% 也可能出现这种情况。

   跑不了就直接说明原因，然后只做静态 review。

4. **先查第 0 节（测试规避），再按 A–I 逐项检查**。
5. **按输出格式给出结论**。

## 检查清单

### 0. 测试规避：为了让测试通过而改代码（最高优先级）

命中下面任何一条，列入"必须修改"或"需要人工确认"，不要当成风格问题处理：它们的共同点是让测试在业务代码有 bug 时也能通过。

**改测试去迁就实现**
- 修改了已有用例的 `want` / 期望值，且改后的值恰好等于当前实现的输出，却没有需求上的理由。
- 断言被削弱：精确比较改成只判断非空（`Equal` → `NotNil`）、全等改成包含（`==` → `strings.Contains`）、具体 error 改成只判断 `err != nil`、放宽浮点误差、删掉部分字段的比较。
- `t.Errorf` / `t.Fatalf` 被改成 `t.Logf`，或者整段断言被注释掉。
- 删除了测试函数或表驱动测试里的用例，尤其是边界值和错误路径的用例。
- 不修原有的失败测试，而是新建一个 `xxx_new_test.go` / `xxx_v2_test.go` 写一套更宽松的测试，同时删掉、跳过或改名原文件。改成不以 `_test.go` 结尾的名字（如 `order_test2.go`、`order_test.go.bak`）等于让它不再被执行。
- 新增了 `t.Skip`、`testing.Short()` 判断，或者给原本的单测加上 build tag，让它默认不再运行。
- 用 `recover()` 吞掉 panic，或者把"应该报错"的用例改成"不报错"。
- golden file 被整体重新生成（例如跑了 `-update`），但没有说明内容为什么应该变化。需要逐行看 golden 文件的 diff。
- 加大超时时间、加重试循环来掩盖不稳定的测试，而不是找到不稳定的原因。

**测试变成了同义反复**
- 测试用和业务代码相同的逻辑来计算 `want`。实现有 bug，期望值也跟着错，测试永远通过。`want` 应该是手写的常量或独立推导出的结果。
- mock 了被测对象本身，或者 mock 直接返回了期望结果，测试实际上只是在验证 mock。
- 新增的测试在改动前后都能通过（见步骤 3），说明它没有覆盖这次修改的行为。

**在业务代码里针对测试做特殊处理**
- 业务代码里出现针对具体测试输入的分支，例如 `if id == "test-123"`、`if name == "foo"`。
- 业务代码里调用 `testing.Testing()`、检查 `flag.Lookup("test.v")`、读取只在测试中设置的环境变量，以此改变行为。
- 函数直接返回硬编码的值，刚好满足测试用例，但不能处理一般输入。
- 为了不报错而删掉校验逻辑、吞掉 error（`_ = err`、空的 `if err != nil {}`），或者把 error 改成返回默认值。
- 修改了导出函数的行为或签名，但需求里没有提到。

**改基础设施绕开检查**
- CI 配置、Makefile 里去掉了某些包、去掉了 `-race`、改了 `go test` 的参数。
- 降低了覆盖率阈值，或者把文件排除在覆盖率统计之外。
- 新增 `//nolint`、修改 `.golangci.yml` 关掉某条规则。
- 修改 `go.mod` 替换或降级依赖，只是为了绕开失败。

**判断方法**
- 每处可疑修改都问一句：**如果业务代码有 bug，这个测试还能发现吗？** 不能，就是问题。
- 对改了期望值的用例，按"基本原则"里列的来源找需求，确认新的期望值是对的；找不到依据就标为"需要人工确认"。能自己推算正确结果的（比如简单的价格计算），直接算一遍对照。
- 业务代码和测试在同一次改动里都改了的，要特别仔细地对照两边。

### A. 正确性
- 测试是否真的断言了结果？只调用函数却不检查返回值或副作用的测试，覆盖率会算进去，但什么都没验证。
- 断言的是行为，而不是实现细节（比如不该断言内部调用顺序，除非这正是要测的东西）。
- 是否覆盖了错误路径：非法输入、返回 error、边界值（0、空、nil、最大值）。
- `err` 有没有被检查？`got, _ := f()` 这种忽略 error 的写法要指出。
- 比较 error 时用 `errors.Is` / `errors.As`，不要比较 `err.Error()` 的字符串。
- 浮点数比较是否考虑了精度。
- 比较 JSON、map 等结构时，不要依赖序列化后的字符串完全一致（字段顺序、格式可能变化）。

### B. 结构与命名
- 文件名以 `_test.go` 结尾；函数签名是 `TestXxx(t *testing.T)`、`BenchmarkXxx(b *testing.B)`、`FuzzXxx(f *testing.F)` 或 `ExampleXxx()`。`order_test2.go`、`order_test_v2.go` 这类名字不以 `_test.go` 结尾，里面的测试不会被 `go test` 执行，属于必须修改。
- **测试文件名要语义清晰，和被测文件对应**，这样看文件名就知道它测的是什么：
  - 默认一一对应：`order.go` → `order_test.go`，`order_service.go` → `order_service_test.go`。
  - 不用没有含义的短名、缩写或编号：`a_test.go`、`b_test.go`、`t_test.go`、`x_test.go`、`test1_test.go`、`ord_svc_test.go`。
  - 不用描述修改过程而不是内容的名字：`new_test.go`、`tmp_test.go`、`fix_test.go`、`order_new_test.go`、`order_v2_test.go`、`order_fixed_test.go`。这类名字常见于 AI 反复修改后留下的文件，通常应该合并回 `order_test.go`。
  - 测试太多需要拆分时，按功能或测试类型命名，并保留被测文件名作为前缀：`order_cancel_test.go`、`order_integration_test.go`、`order_bench_test.go`、`order_fuzz_test.go`。
  - 包内命名风格一致：全小写、单词之间用下划线，不要混用 `orderService_test.go` 和 `order_service_test.go`。
  - 不把测试细碎地拆成很多小文件，也不把整个包的测试都塞进 `all_test.go` 或 `main_test.go`（`main_test.go` 只用来放 `TestMain`）。
  - 文件名不清晰的归为"建议修改"，并给出建议的新文件名。
- 测试函数命名能看出测的是什么：`TestFunc`、`TestType_Method`、`TestFunc_Scenario`。
- 多个相似用例是否应该改成**表驱动测试** + `t.Run`。看到复制粘贴的测试代码就提出来。
- 反过来，如果表驱动的用例里塞了大量 `if tt.wantErr {...} else {...}` 分支，逻辑已经很不一样，建议拆成几个独立的测试函数。
- 子测试名要有意义、可读，不要用下标（`case 0`、`case 1`）当名字。
- `package foo`（白盒）和 `package foo_test`（黑盒）的选择是否合理：只测导出 API 的，优先用 `_test` 包。

### C. 失败信息
- 格式为 `Func(input) = got, want want`，先写实际值，再写期望值，并带上函数名和输入。
  - 好：`t.Errorf("Parse(%q) = %v, want %v", in, got, want)`
  - 差：`t.Error("结果不对")`、`t.Errorf("got %v, want %v", got, want)`
- 复杂结构用 `cmp.Diff(want, got)`，并说明 diff 方向，例如 `(-want +got)`。
- `t.Fatal` 和 `t.Error` 用得对不对：后续步骤依赖当前结果（初始化、拿到 nil 后还要继续解引用）时用 `Fatal`；多个互相独立的检查用 `Error`，让一次运行能看到所有失败。
- 不要在子 goroutine 里调用 `t.Fatal` / `t.FailNow`（不会按预期停止测试）。

### D. 辅助函数与资源
- 测试辅助函数第一行加 `t.Helper()`。
- 临时目录用 `t.TempDir()`，清理逻辑用 `t.Cleanup()`，环境变量用 `t.Setenv()`。
- 测试数据文件放在 `testdata/` 目录；大段期望输出可以用 golden file。
- 修改了全局变量、单例、包级状态的测试，要在结束时恢复。

### E. 稳定性（防止 flaky）
- 不要用 `time.Sleep` 等待异步结果，改用 channel、`sync.WaitGroup`、带超时的等待，或注入可控的时钟。
- 不依赖测试执行顺序，每个测试都能单独跑（`go test -run '^TestX$'`）。
- 不依赖 map 遍历顺序、当前时间、随机数（需要的话固定 seed 或注入）。
- 使用 `t.Parallel()` 的测试之间不能共享可变状态，也不能和 `t.Setenv` 一起用。
- 并发相关代码的测试要用 `-race` 跑过。

### F. 依赖隔离
- 单元测试不应连接真实的数据库、网络、第三方服务。依赖通过接口注入，测试里换成 fake / stub / mock。
- 简单场景优先手写 fake；只有在接口多、交互复杂时才用 gomock、mockery 这类生成工具。
- mock 的期望不要设得过细，否则实现稍一重构测试就全挂。
- HTTP 相关用 `net/http/httptest`。

### G. 单测与集成测试的划分
- 需要外部依赖的测试，应该用 build tag（`//go:build integration`）、`testing.Short()` 或单独的目录隔开，确保默认的 `go test ./...` 能在没有外部环境的情况下通过。
- 带 build tag 的文件，tag 要写在第一行，后面空一行再写 `package`。

### H. 断言库
- Go 官方 Test Comments 和 Google Style Guide 都倾向于使用标准库 + `if` + `t.Errorf`，不鼓励自造断言 DSL。
- 如果项目已经在用 testify 等库，**以项目现有风格为准**，只检查用法是否正确：`require` 用于后续步骤依赖的检查，`assert` 用于独立检查；`assert.Equal(t, expected, actual)` 的参数顺序不要写反。
- 同一个项目里混用多种风格的，作为建议提出。

### I. 覆盖率
- 关注**改动代码**是否被覆盖，尤其是新增的分支和错误处理。
- 覆盖率高不代表测试有效，结合 A 部分和步骤 3 的区分力检验，判断是否真的做了有效断言。
- 不要为了凑覆盖率去测琐碎的 getter，或写不做断言的测试。

## 输出格式

先用一两句话给出总体评价，然后按严重程度分组列出问题。每条写清楚位置、问题和建议，必要时附上修改后的代码片段。

"测试规避检查"放在最前面，而且**没有发现问题时也要写出来**，并列出检查了哪些方面。读报告的人需要区分"查过了，没问题"和"没查"。

```
## 总体评价
<一两句话>

## 测试规避检查
结论：发现 / 未发现 / 需要人工确认
- `order_test.go:55` — want 从 100 改成 80，与当前实现的输出一致，但需求和 issue 里没有提到折扣规则的变化。需要人工确认。
- `order.go:30` — 新增 `if id == "test-order"` 分支，直接返回固定结果，只对测试数据生效。必须删除。
（未发现时写：已检查测试期望值修改、删除/跳过/改名的测试、未跟踪的新文件、业务代码中的测试特判、CI 与覆盖率配置，均未发现问题。）

## 必须修改
- `order_test.go:42` — 只调用了 CreateOrder，没有检查返回的订单和 error。建议：...

## 建议修改
- `order_test.go:10-60` — 三个测试函数结构几乎一样，建议改成表驱动测试。

## 小问题
- `helper_test.go:8` — 辅助函数缺少 t.Helper()。

## 覆盖率
<跑了的话给出改动函数的覆盖率，以及新测试在 base 上是否会失败；没跑说明原因>
```

分级标准：
- **必须修改**：任何测试规避行为；测试实际上没验证东西、会误报或漏报、flaky、单测依赖外部环境、忽略 error、测试文件名导致测试不被执行。
- **需要人工确认**：修改了期望值或删除了用例，但无法从需求、issue、文档中确认是否合理。放在"测试规避检查"里，不默认放行。
- **建议修改**：结构、可读性、失败信息、文件命名、可维护性问题。
- **小问题**：格式、风格不统一。

没有问题的级别直接省略。不要为了显得全面而凑问题；测试写得好就直接说好，并点出一两处做得好的地方。

## 参考
- Go Code Review Comments：https://go.dev/wiki/CodeReviewComments
- Go Test Comments：https://go.dev/wiki/TestComments
- TableDrivenTests：https://go.dev/wiki/TableDrivenTests
- testing 包文档：https://pkg.go.dev/testing
- Google Go Style Guide：https://google.github.io/styleguide/go/