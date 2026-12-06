# 推荐基线与判断规则

撰写清单时，将探查结果逐项与本文件对照。基线定义默认推荐配置及原因，判断规则定义特殊场景下的调整方案。

## 目录
1. 默认方案
2. 本机 CLI 基线
3. 本机配置基线
4. k3s 节点配置基线
5. 判断规则
6. 验证步骤

---

## 1. 默认方案

- **本机编译，远程执行 kubectl**：通过 `ssh <SSH_HOST> kubectl ...` 在 k3s 节点执行，本机无需安装 kubectl、无需 kubeconfig，也不必对本机开放节点的 6443 端口。
- **产物推送**：
  - Go：通过 `kubectl exec -i <pod> -- sh -c 'cat > 路径.new'` 将二进制流式写入容器，校验字节数后用 `mv` 原子替换。直接覆盖运行中的二进制会触发 `Text file busy`，`mv` 替换文件名可避免该报错。
  - Python：将代码打包为 tar 经管道解压至容器，解压前备份旧目录。
- **服务重启**：在容器内执行 `systemctl restart <服务名>`。该操作仅重启服务进程而不重建容器，写入容器可写层的文件不会丢失。
- **日志查看**：在容器内执行 `journalctl -u <服务名>`。服务输出进入容器内 journald，而 `kubectl logs` 只能看到 systemd 自身输出。
- **统一入口**：上述步骤封装于 ops-skill-gen 生成的 `.agents/skills/<服务名>-ops/scripts/deploy.sh`。`.agents/skills/` 是多种 Coding Agent 通用的加载目录，Agent 统一调用该脚本，不手工拼接多层引号命令。

## 2. 本机 CLI 基线

按对 Agent 闭环（改代码 → 本地检查 → 编译、上传、重启 → 看日志、调接口）的作用分三档。只推荐能让闭环跑通或少跑远程往返的工具。

### 2.1 必需：缺失即阻塞

生成器和生成的 `deploy.sh` 在本机实际调用这些工具，缺一项闭环就跑不通。

| 工具 | 适用 | 用途与要求 |
|---|---|---|
| ssh | 全部 | 所有远程操作经 `ssh <SSH_HOST> kubectl ...`；需支持 `ssh -G`，即 OpenSSH 6.8 及以上 |
| bash | 全部 | `deploy.sh` 为 bash 脚本 |
| git | 全部 | commit hash 作为版本号 |
| python3 | 全部 | 运行 ops-skill-gen 的生成脚本；Python repo 还用于本地语法检查，小版本尽量与容器一致 |
| go | Go repo | 本机交叉编译；版本不低于 `go.mod` 的 `go` 指令，有 `toolchain` 指令时以其为准 |
| tar | Python repo | 打包源码流式推入容器 |

### 2.2 提效：缺失记为建议

只报“适用”列与 repo 语言匹配的工具。

| 工具 | 适用 | 如何提效 |
|---|---|---|
| golangci-lint | Go repo | 用户要求本地检查时，生成的 `CHECK_CMD` 检测到即在 `go vet` 之后运行，比 `go vet` 多拦一批问题；已内含 staticcheck。repo 没有 `.golangci` 配置时只报相对 HEAD 新增的问题，不被存量告警挡住。部署流程默认不跑检查 |
| ruff | Python repo | 用户要求本地检查时由 `CHECK_CMD` 运行，可发现未定义变量、错误 import 等 `compileall` 无法检测的问题 |
| uv | Python repo | 快速安装与容器同小版本的 Python 并建 `.venv` |
| rg（ripgrep） | 全部 | Agent 频繁搜索代码，rg 比 grep 快且默认忽略 `.gitignore` 中的文件；Claude Code 自带，其他 Agent 依赖系统安装 |

`deploy.sh` 自带 SSH 连接复用。`~/.ssh/config` 里再配 `ControlMaster`（第 3.1 节），Agent 手写的 ssh 也能复用连接。

### 2.3 无需推荐

kubectl（默认远程执行方案用不到）、jq、curl、docker、helm、rsync、dlv、k9s、sshpass 等。`deploy.sh` 不调用它们，`api` 子命令在节点或容器内发请求，本机无需 curl。Agent 需要非交互、纯文本或 JSON 输出、执行即退出的命令：交互式 TUI 会阻塞执行，sshpass 会将密码暴露在命令行中，应使用 SSH 密钥替代。用户已安装的工具无需建议卸载。

### 2.4 安装命令

Debian / Ubuntu，其他发行版按探查到的包管理器调整：

```bash
sudo apt install -y openssh-client git python3 tar ripgrep
```

- Go：从 go.dev/dl 下载对应版本，解压至 `/usr/local/go`。
- golangci-lint：`curl -sSfL https://raw.githubusercontent.com/golangci/golangci-lint/HEAD/install.sh | sh -s -- -b "$(go env GOPATH)/bin"`。
- uv：`curl -LsSf https://astral.sh/uv/install.sh | sh`；同版本 Python 与 ruff：`uv venv --python <容器小版本> && uv pip install ruff`，再将 `.venv/bin` 加入 `PATH` 或执行前 `source .venv/bin/activate`。
- zsh 用户安装新工具后执行一次 `rehash`，刷新命令缓存。

## 3. 本机配置基线

### 3.1 SSH

使用密钥免密登录，在 `~/.ssh/config` 中为 k3s 节点配置别名：

```sshconfig
Host b
  HostName <节点IP>
  User <节点登录用户>
  IdentityFile ~/.ssh/id_ed25519_b
  BatchMode yes
  ConnectTimeout 5
  ServerAliveInterval 30
  ServerAliveCountMax 3
  StrictHostKeyChecking accept-new
  ControlMaster auto
  ControlPath ~/.ssh/cm-%r@%h-%p
  ControlPersist 10m
```

关键选项说明：

- `BatchMode yes`：需要交互输入时直接报错退出，避免弹出提示卡死 Agent。
- `ControlMaster` 与 `ControlPersist`：复用 SSH 连接，省去重复握手。`deploy.sh` 已自带，配在这里让手写的 ssh 也受益。`ssh -G` 会把 `10m` 显示为 `600`，两者等价；已配置复用即视为就绪，不必报。

用 `ssh -G <别名>` 核对生效配置，探查脚本的 `host[<SSH_HOST>]` 行即来自该命令；行尾注明"~/.ssh/config 中没有这个 Host"时，说明尚未为节点配置别名。

建立免密登录的参考命令：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_b -N ""
ssh-copy-id -i ~/.ssh/id_ed25519_b.pub <user>@<ip>
```

### 3.2 Shell 环境变量

建议配置的变量：

```bash
export PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=
```

Go 项目需将 `/usr/local/go/bin` 与 `$HOME/go/bin` 加入 `PATH`。

写入位置按用户 shell 区分：

- **zsh**：写入 `~/.zshenv`。Agent 通常以非交互方式执行 `zsh -c`，不会读取 `~/.zshrc`，但每次都会读取 `~/.zshenv`。探查脚本中"从零启动的非交互 zsh"一节即反映仅靠 `~/.zshenv` 生效的结果。
- **bash**：`bash -c` 不读取任何启动文件；`bash -lc` 读取 `~/.bash_profile` 或 `~/.profile`，Ubuntu 的 `~/.profile` 会再 source `~/.bashrc`，但 `~/.bashrc` 开头的 `case $- in *i*) ;; *) return;; esac` 会让它立刻返回。因此变量写在 `~/.bashrc` 顶部该 `case` 之前，交互 shell、ssh 与 `bash -lc` 都能读到；也可配置在 Agent 自身的环境变量中。探查脚本中"从零启动的非交互 bash 登录 shell"一节即反映 `bash -lc` 能读到的结果。

**zsh 通配符注意点**：zsh 会在本机提前展开远程命令里的 `*` 和 `[ ]`，匹配失败直接报 `no matches found`，导致命令发不到节点。整条远程命令必须用单引号包裹；生成的运维 skill 已内置该规则，无需写入其他 Agent 指令文件。

### 3.3 Go

- 在项目目录执行 `go mod download` 预热依赖缓存，后续保持增量编译。
- 依赖下载受阻时，配置 `go env -w GOPROXY=https://goproxy.cn,direct`。探查到的 `GOPROXY` 已为可用镜像时无需提及。

### 3.4 Python

在本机建立与容器同小版本的 `.venv` 用于语法检查和运行 ruff；版本不一致时用 uv 安装对应版本，命令见第 2.4 节。

## 4. k3s 节点配置基线

1. **专用非 root 用户**：使用普通用户供本机 SSH 密钥免密登录。
2. **免 sudo 执行 kubectl**：以下两步缺一不可：

   ```bash
   # ① 复制 k3s.yaml 给当前用户，属主设为该用户，权限 600
   sudo mkdir -p /home/<user>/.kube
   sudo cp /etc/rancher/k3s/k3s.yaml /home/<user>/.kube/config
   sudo chown -R <user>: /home/<user>/.kube && sudo chmod 600 /home/<user>/.kube/config
   # ② 使非交互 ssh 也能读取 KUBECONFIG；登录 shell 为 bash 写 ~/.bashrc，zsh 写 ~/.zshenv
   sed -i '1i export KUBECONFIG=$HOME/.kube/config  # remote-ops' ~/.bashrc
   ```

   - **第 ② 步的原因**：k3s 默认将 `/usr/local/bin/kubectl` 软链到 `k3s`，探查脚本的 `kubectl_path` 会显示 `-> .../k3s`。k3s 内置 kubectl 未设置 `KUBECONFIG` 时只读 `/etc/rancher/k3s/k3s.yaml`，不读 `~/.kube/config`，因此只做第 ① 步仍会报 permission denied。若 `kubectl_path` 指向独立安装的 kubectl，仅需第 ① 步。
   - **写在 `.bashrc` 第一行的原因**：`ssh <SSH_HOST> 'cmd'` 属于非交互执行，Debian / Ubuntu 的 bash 会读 `~/.bashrc`，但文件开头的 `case $- in *i*)...` 会使其立刻返回，其后的 export 均不生效。zsh 非交互时只读 `~/.zshenv`。

3. **探查结果对应处理**：
   - `kubectl_access: only via sudo k3s kubectl`：列为阻塞项。结合 `user_kubeconfig` 和 `KUBECONFIG_env` 精准给出缺失步骤：`user_kubeconfig: MISSING` 缺第 ① 步且通常缺第 ② 步；`user_kubeconfig` 存在但 `KUBECONFIG_env: <unset>` 且为 k3s 内置 kubectl，则只缺第 ② 步。
   - `kubectl_access: FAILED`：先通过 `service[k3s]` 或 `sudo k3s kubectl get nodes` 确认 k3s 正在运行，再按上述步骤排查。
   - 验证：`ssh <SSH_HOST> kubectl get nodes` 无需 sudo 即可列出节点。

4. **MySQL 访问配置（宿主机或容器内）**：仅在服务涉及数据库时需要。数据库为 MySQL 5.7 或 8.0（共享库或独立库），生成的 skill 支持两条路径：

   - **路径 A：宿主机访问（`DB_VIA=host`，默认）** — 节点本机装有 `mysql` 和 `mysqldump`，通过 `ssh <SSH_HOST>` 在节点执行。
     - 缺少客户端时执行 `sudo apt install -y mysql-client`（宿主机无 `sudo` 时改走路径 B 或联系管理员）。客户端 8.0 连接服务端 5.7 同样可用，生成的 skill 会自动附加 `--column-statistics=0`。
     - 登录凭据优先通过登录用户的 `~/.my.cnf`（权限 `600`）提供，也可通过 `DB_HOST` / `DB_PORT` / `DB_USER` / `DB_PASS_CMD` 指定：

       ```bash
       ssh <SSH_HOST> 'umask 077; cat > ~/.my.cnf'    # 输入以下内容，Ctrl-D 结束
       [client]
       user=<数据库账号>
       password=<密码>
       host=127.0.0.1                                 # 仅在 MySQL 不提供本机 socket 时添加
       ```

       账号的主机限制须与连接方式匹配：走 socket 对应 `'账号'@'localhost'`，走 TCP `127.0.0.1` 对应 `'账号'@'127.0.0.1'`，否则会报 `Access denied`。
   - **路径 B：容器内访问（`DB_VIA=pod`）** — 宿主机无 `~/.my.cnf`、无 `sudo`，或数据库域名解析（如 `mysql.cloud.vt`）、Unix socket、平台凭据工具（如 `/sf/bin/passwd-tool`）和密钥材料都在业务容器内时，直接在目标 Pod 容器内执行 `mysql` 与 `mysqldump`。
     - 诊断时直接读取容器内的服务配置、初始化脚本和平台凭据工具，把地址、端口、socket、用户和取密命令写入 `DB_HOST`、`DB_PORT`、`DB_SOCKET`、`DB_USER`、`DB_PASS_CMD`；若 `probe_db.sh` 的 `mysqldump_test` 报 2002（socket 路径不匹配），按 `socket:` 输出填入 `DB_SOCKET` 并留空 `DB_HOST`。`deploy.sh` 执行时在容器内通过 `MYSQL_PWD` 动态注入密码，快照流式写回宿主机 `~/.remote-ops/db-snapshots/`。
   - **权限要求**：只读查询需要 `SELECT`；mock 与重置需要 `INSERT, UPDATE, DELETE, DROP`，其中 `TRUNCATE` 依赖 `DROP` 权限。可从 `probe_db.sh` 的 `grant:` 行确认。
   - **验证**：`probe_db.sh`（宿主机或 `--pod` 模式）能成功列出目标库表，或生成后执行 `$D db-tables` 正常返回行数。
   - 数据库问题不影响部署，不计入阻塞项；级别见第 5.2 节。

## 5. 判断规则

“级别”列决定条目写在清单哪一节，定义见 `assets/report-template.md` 的“分级”：`阻塞`、`风险`、`建议` 单独成条；`事实` 不成条，写进“环境现状”表。

### 5.1 部署链路

| 探查情况 | 级别 | 影响 | 推荐处理 |
|---|---|---|---|
| SSH 连接失败 | 阻塞 | 无法探查节点与 Pod | 列为 B1，节点与 Pod 范围标 `[?]`，其余照常输出，`status` 写 `blocked` |
| 本机缺第 2.1 节必需工具 | 阻塞 | 生成器或 `deploy.sh` 跑不起来 | 给出第 2.4 节的安装命令 |
| kubectl 需要 sudo 或失败 | 阻塞 | 所有远程操作不可用 | 按第 4 节第 3 项精准给出缺失步骤 |
| Pod 的 `pid1` 不是 systemd | 阻塞 | systemctl 方案失效；服务即 PID 1，重启会重建容器并丢失可写层改动 | 结论一句话说明；替代方案为代码挂载 hostPath / PVC 卷配合 `kubectl rollout restart`，或重建镜像 |
| 找不到目标 Pod 或服务 | 阻塞 | 无法确定部署目标 | 列出候选，请用户指定 |
| 容器缺少 `sh` | 阻塞 | 所有 `kubectl exec ... sh -c` 不可用 | 极少见，提示需调整部署方案 |
| 同一代码目录被多个 unit 导入，用户只指定了其中一个 | 风险 | 只重启一个服务时，其余服务继续跑旧代码 | 将伴随服务写入 `SERVICE_PEERS`，`deploy.sh` 在主服务重启存活后自动联动重启 |
| `cgo_files > 0` 或存在 `cgo_deps` | 风险 | 无法以 `CGO_ENABLED=0` 静态编译 | 提示在与容器 `libc` 一致的环境编译 |
| `go.mod` 要求版本高于本机 go | 风险 | 编译失败或触发自动下载工具链 | 升级本机 Go |
| unit 中 `User=` 非 root | 风险 | 新写入文件需对该用户可读可执行 | 提醒核对目标路径文件权限 |
| repo 的 `*.service` 与容器内 unit 的 `ExecStart` 或路径不一致 | 风险 | 按 repo 理解的启动方式与线上不符 | 指出差异，以容器内为准 |
| repo 已有 `deploy.sh` 或已有运维 skill | 风险 | 与新生成的 skill 功能重叠 | 说明差异，由用户决定是否保留 |
| `AGENTS.md` / `CLAUDE.md` 含部署说明 | 风险 | 可能与生成的运维 skill 冲突 | 由用户决定，本插件不修改这些文件 |
| 本机 python 版本与容器 `python3_version` / `python_version` 不一致 | 建议 | 本地语法检查结果不完全可信 | 用同版本 Python 建 `.venv`；Python 2 项目配置 `PY_BIN` 指向本机 Python 2，不推荐 ruff |
| 本机缺第 2.2 节提效工具（按“适用”列筛选） | 建议 | 本地检查或搜索少一层 | 给出安装命令 |
| 本机非 Linux，如 Darwin / MINGW | 建议 | 本插件仅适配 Linux | 提醒换用 Linux、虚拟机或 WSL2，不阻塞生成 |
| 部署路径在 `/` overlay | 事实 | 改动在容器可写层，Pod 重建后丢失 | 环境现状写“临时：Pod 重建后回到镜像版本”；`PERSISTENT=no` |
| 部署路径在 hostPath / PVC 卷 | 事实 | 替换产物在 Pod 重建后保留 | 环境现状写“持久”；`PERSISTENT=yes` |
| `replicas > 1` 或 `SELECTOR` 命中多个 Pod | 事实 | 需同步替换全部副本 | `deploy.sh` 并行处理全部副本，环境现状写副本数 |
| `container_count > 1` | 事实 | `kubectl exec` 必须显式指定容器 | 填写 `CONTAINER` |
| 节点或容器架构为 `aarch64` | 事实 | Go 默认交叉编译产物为 `amd64` | 设置 `GOARCH=arm64` |
| 容器缺少 `tar` | 事实 | Python 代码无法用 tar 解包 | `HAS_TAR=no`，`deploy.sh` 自动改用容器内 python3 解包 |
| `~/.ssh/config` 的生效值已符合第 3.1 节（含单位写法不同但等价，如 `10m` 与 `600`） | — | 无 | 不报 |

### 5.2 数据库

数据库问题都不影响部署，不会是阻塞。

| 探查情况 | 级别 | 影响 | 推荐处理 |
|---|---|---|---|
| 服务自身配置中的 DB 账号登录失败（如密码已改但存量长连接尚在） | 风险 | 服务重启或断线重连后连不上库 | 写明配置文件:行号与报错原文，交平台侧或 DBA |
| 其他服务或其他库的表存在外键指向本服务表 `fk:` | 风险 | 清空本服务表会破坏对方关联数据 | 写明外键，`db-reset` 前告知用户 |
| 本服务的表被启动脚本或同步任务读取（如同步到网关、注册中心） | 风险 | 清空后下次重启会把空数据同步出去 | 写明触发点；种子数据补齐前不要 `db-reset`，误清后 `D db-restore before-reset` |
| 宿主机与容器内都找不到可用连接路径 | 建议 | `D db` 系列命令不可用 | `DB_TABLES_VERIFIED=no`，按第 4 节第 4 项给出配置方法 |
| 账号缺 `INSERT` / `DELETE` / `DROP` 权限 | 建议 | mock 与重置会失败，只读查询正常 | 写明缺失权限交 DBA 处理 |
| repo 缺少种子数据或 mock SQL 文件 | 建议 | `db-reset` 仅清空，`db-mock` 无现成文件 | 建立 `db/seed.sql` 和 `db/mock/`，内容仅限本服务的表 |
| 库中有前缀相似但 repo 未引用的表 | 建议 | 可能是废弃表或其他服务的表 | 不写入 `DB_TABLES`，列出请用户确认 |
| 宿主机 `db_login: FAILED` 或 `my_cnf: MISSING`，但容器内可连 | 事实 | 宿主机侧不能直接连库 | 改用 `DB_VIA=pod` + `DB_PASS_CMD`（若走非默认 socket 同步填 `DB_SOCKET`），环境现状写访问路径；**不要**建议在宿主机建 `~/.my.cnf` |
| 库中含迁移版本元表（`migrate_version`、`alembic_version`、`schema_migrations` 等） | 事实 | 放入 `DB_TABLES` 会被 `db-reset` 清空，破坏迁移状态 | 排除在 `DB_TABLES` 之外，环境现状注明已排除 |
| 无表名线索、`sql_files` 与 `db_drivers` | 事实 | 本服务不涉及数据库 | `DB_TABLES` 写 `[]`，doctor 块数据库行写 `[–] 不涉及` |

## 6. 验证步骤

以下命令供清单条目的“验证”字段和“下一步”挑选，只放与本次发现相关的，不整段照抄：

```bash
ssh <SSH_HOST> hostname                  # 验证免密登录
ssh <SSH_HOST> kubectl get nodes         # 验证免 sudo 执行 kubectl
zsh -c 'echo $PAGER; go version'         # 验证非交互 shell 环境变量与 Go，按实际 shell 调整
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status                                # 验证 Pod 匹配与容器内服务状态
$D go && $D logs 50                      # 验证完整部署流程，Python 项目用 py
$D db-tables                             # 涉及数据库时验证连接与表清单
```
