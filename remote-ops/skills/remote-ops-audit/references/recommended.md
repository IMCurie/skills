# 推荐基线与判断规则

生成清单时，逐项拿探查结果和本文件对照。基线描述的是“默认推荐什么、为什么”；判断规则描述的是“探查到某种情况时，推荐要怎么变”。

## 目录
1. 默认方案
2. A 的 CLI 基线
3. A 的配置基线
4. B 的配置基线
5. 判断规则
6. 验证步骤

---

## 1. 默认方案

- **A 负责编译。** kubectl 通过 `ssh <B> kubectl ...` 在 B 上执行，所以 A 不需要装 kubectl，不需要 kubeconfig，也不需要对 A 开放 B 的 6443 端口。
- **推送产物：**
  - Go：`kubectl exec -i <pod> -- sh -c 'cat > 路径.new'` 把二进制流式写进容器，比对 sha256 后用 `mv` 原子替换。直接覆盖正在运行的二进制会报 `Text file busy`，用 mv 换掉文件名则不会。
  - Python：把代码 tar 打包，经管道解压进容器，解压前先备份目录。
- **重启：** 在容器内执行 `systemctl restart <服务名>`。重启的只是服务进程，容器不重启，所以写进容器可写层的文件不会丢。
- **日志：** 在容器内执行 `journalctl -u <服务名>`。服务的输出进的是容器里的 journald，`kubectl logs` 只能看到 systemd 自己的输出。
- **统一入口：** 以上步骤全部封装在 deploy-skill-gen 生成的项目专用运维 skill 里，路径是 `.agents/skills/<服务名>-ops/scripts/deploy.sh`。`.agents/skills/` 是多种 Coding Agent 共同读取的位置。Agent 只调用这个脚本，不自己拼多层引号的命令。

## 2. A 的 CLI 基线

| 工具 | 级别 | 条件和说明 |
|---|---|---|
| ssh（openssh-client） | 必需 | 需要支持 `ssh -G`，即 OpenSSH 6.8 以上 |
| bash | 必需 | deploy.sh 是 bash 脚本 |
| git | 必需 | 用 commit 号当版本号 |
| tar、sha256sum | 必需 | 在 coreutils / tar 里，一般已有 |
| go | repo 有 go.mod 时必需 | 版本不低于 go.mod 里的 `go` 指令；如果有 `toolchain` 指令，以它为准 |
| python3 | repo 是 Python 时必需 | 小版本最好和容器内一致 |
| jq | 建议 | 在 A 上处理 `ssh <B> kubectl ... -o json` 返回的 JSON |
| ruff | repo 是 Python 时建议 | 能抓到未定义变量、写错的 import 等 `compileall` 发现不了的错误 |

**不需要**：kubectl（默认的远程执行方式下用不到）、docker、helm、rsync、k9s、sshpass、tig、ncdu、delta、duf、httpie。

不需要的原因：Agent 要的是不交互、输出纯文本或 JSON、跑完就退出的命令。交互式 TUI 会让 Agent 卡住；sshpass 会把密码暴露在命令行里，应该用密钥登录替代。

**安装命令**（Debian / Ubuntu；其他发行版按探查到的包管理器调整）：

```bash
sudo apt install -y openssh-client git jq python3 python3-venv tar
```

- Go：从 go.dev/dl 下载对应版本，解压到 `/usr/local/go`。
- ruff：`python3 -m venv .venv && .venv/bin/pip install ruff`。
- zsh 用户装完新工具后执行一次 `rehash`，否则 zsh 可能还用着旧的命令缓存。

## 3. A 的配置基线

### 3.1 SSH

用密钥免密登录，并在 `~/.ssh/config` 里给 B 配一个别名：

```
Host b
  HostName <B的IP>
  User <B上的用户>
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

几个关键选项的作用：

- `BatchMode yes`：遇到需要输入的情况直接报错退出，不会弹出提示把 Agent 卡住。
- `ControlMaster` / `ControlPersist`：复用连接。默认方案里每条 kubectl 都要走一次 ssh，开了这个之后，除了第一次以外几乎没有握手开销。

用 `ssh -G <别名>` 的输出检查这些选项。探查脚本输出的 `host[...]` 行就是这个命令的结果。

建立免密登录的命令：

```bash
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_b -N ""
ssh-copy-id -i ~/.ssh/id_ed25519_b.pub <user>@<ip>
```

### 3.2 Shell 环境变量

需要设置的变量：

```bash
export PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=
```

另外，Go 的路径（`/usr/local/go/bin` 和 `$HOME/go/bin`）要加进 PATH。

变量写在哪里，取决于用户的 shell：

- **zsh：写进 `~/.zshenv`。** Agent 一般用非交互的 `zsh -c` 执行命令，这种方式不读 `~/.zshrc`，但每次都会读 `~/.zshenv`。探查脚本里“从零启动的非交互 zsh”那一节，显示的就是只靠 `~/.zshenv` 能拿到什么。
- **bash：** 非交互的 bash 不读 `~/.bashrc`。可以把变量写在 Agent 自己的环境变量配置里，或者写进 `~/.bashrc` 中 Ubuntu 默认那行 `case $- in *i*) ;; *) return;; esac` 之前。

**zsh 通配符的坑：** zsh 会在 A 本地展开远程命令里的 `*` 和 `[ ]`，匹配不上时直接报 `no matches found`，命令根本发不到 B。解决办法是把整条远程命令用单引号包起来。生成的运维 skill 已经包含这条规则，不需要另外写进任何 Agent 指令文件。

### 3.3 Go

- 在项目目录执行一次 `go mod download` 预先下载依赖。编译缓存会保留，之后都是增量编译。
- 依赖下载慢或失败时（常见于国内网络），设置 `go env -w GOPROXY=https://goproxy.cn,direct`。探查到的 GOPROXY 已经是可用的镜像时，不用提。

### 3.4 Python

在 A 上建一个和容器同小版本的 venv（`.venv`），用来做语法检查和跑 ruff。版本不一致时，可以用 uv 或 pyenv 装对应的版本。

## 4. B 的配置基线

1. **专用用户。** 用一个非 root 的普通用户，A 能用密钥免密 SSH 登录它。
2. **这个用户不用 sudo 就能执行 kubectl。** 分两步，缺一不可：

   ```bash
   # ① 把 k3s.yaml 复制给这个用户，权限 600，属主是它自己
   sudo mkdir -p /home/<user>/.kube
   sudo cp /etc/rancher/k3s/k3s.yaml /home/<user>/.kube/config
   sudo chown -R <user>: /home/<user>/.kube && sudo chmod 600 /home/<user>/.kube/config
   # ② 让非交互的 ssh 命令也能读到 KUBECONFIG（login shell 是 bash 时；zsh 写进 ~/.zshenv）
   sed -i '1i export KUBECONFIG=$HOME/.kube/config  # remote-ops' ~/.bashrc
   ```

   为什么要第 ② 步：k3s 安装时，`/usr/local/bin/kubectl` 是指向 `k3s` 的符号链接（`probe_remote.sh` 的 `kubectl_path` 会显示 `-> .../k3s`）。k3s 自带的 kubectl 在没有 `KUBECONFIG` 时只读 `/etc/rancher/k3s/k3s.yaml`，不读 `~/.kube/config`，所以只做第 ① 步仍然会报 permission denied。

   为什么要写在 `.bashrc` 第一行：`ssh b 'cmd'` 是非交互执行。Debian / Ubuntu 的 bash 在这种情况下仍会读 `~/.bashrc`，但文件开头的 `case $- in *i*)...` 会让它立刻返回，写在这一行之后的设置都不会生效。zsh 非交互时只读 `~/.zshenv`。

   `kubectl_path` 指向独立安装的 kubectl（不是 k3s）时，只做第 ① 步就够了。

3. **探查结果的对应关系：**
   - `kubectl_access: only via sudo k3s kubectl`：列为 ⛔。看 `user_kubeconfig` 和 `KUBECONFIG_env`，只给出还缺的那一步：`user_kubeconfig: MISSING` 缺第 ①（通常第 ② 步也缺）；`user_kubeconfig` 已存在但 `KUBECONFIG_env: <unset>` 且 kubectl 是 k3s，缺第 ②。
   - `kubectl_access: FAILED`：先确认 k3s 在运行（看 `service[k3s]` 或者 `sudo k3s kubectl get nodes`），再按上面处理。
   - 验证：`ssh <B> kubectl get nodes` 不用 sudo 就能列出节点。

4. **数据库（可选，服务用到数据库时）。** 数据库是 B 本机上的 MySQL（5.7 或 8.0），不在 Pod 里，所有服务的表在同一个库里。生成的 skill 通过 `ssh <B>` 在 B 上执行 `mysql` / `mysqldump`，所以要求：

   - B 上有 `mysql` 和 `mysqldump`（`probe_remote.sh` 的 `mysql_client`、`mysqldump`）。缺的话：`sudo apt install -y mysql-client`。客户端是 8.0、服务端是 5.7 也可以：生成的 skill 会自动给 8.0 的 mysqldump 加上 `--column-statistics=0`。
   - 登录用户能免密码登录数据库：`~/.my.cnf` 存在、权限 600。账号和密码问用户或 DBA 要，由用户自己写入，不经过 Agent：

     ```bash
     ssh <B> 'umask 077; cat > ~/.my.cnf'    # 然后输入下面几行，Ctrl-D 结束
     [client]
     user=<数据库账号>
     password=<密码>
     host=127.0.0.1                           # 只有 MySQL 不提供本机 socket 时才需要这一行
     ```

     账号的主机部分要和连接方式对上：走 socket 是 `'账号'@'localhost'`，走 `host=127.0.0.1` 是 `'账号'@'127.0.0.1'`。对不上时报 `Access denied for user '…'@'127.0.0.1'`。

   - 这个账号对共用的库要有 `SELECT`（查询）；要用 mock 和重置，还要有 `INSERT, UPDATE, DELETE, DROP`（`TRUNCATE` 需要 `DROP` 权限）。`probe_db.sh` 的 `grant:` 行可以看到。
   - 验证：`ssh <B> 'mysql -N -e "SELECT 1"'` 输出 `1`。

   数据库的问题都不影响部署，列为 ⚠️，不算 ⛔。

## 5. 判断规则

| 探查到的情况 | 影响 | 推荐 |
|---|---|---|
| A 已有 kubectl，`local_kubeconfig: exists`，并且能连上 B | A 可以直接执行 kubectl | 两种方式都行。默认仍推荐远程执行，配置更少；并告诉用户 `KUBE_HOST= ./deploy.sh ...` 可以切换到本地 kubectl |
| Pod 的 `pid1` 不是 systemd | systemctl 方案不成立。服务进程本身就是 PID 1，重启它就等于重启容器，写在可写层的改动会全部丢失 | 在清单开头明确告知。替代方案：把代码放到 hostPath 或 PVC 卷上，再用 `kubectl rollout restart`；或者重建镜像 |
| 目标路径的挂载点是某个卷（hostPath / PVC） | 替换后即使 Pod 重建也会保留 | 注明“持久”。也可以直接写到 B 宿主机上对应的目录 |
| 目标路径的挂载点是 `/`（overlay） | 文件写在容器可写层，Pod 重建后丢失 | 注明“临时”：Pod 重建后重新执行 deploy.sh；代码稳定后应该打进镜像 |
| 容器里缺 tar | deploy.sh 的 Python 同步会失败 | 改成逐个文件用 `cat` 流式写入，或者换一个带 tar 的基础镜像 |
| 容器里缺 sha256sum | Go 上传后的校验会失败 | 改用 md5sum，或者删掉校验那一行 |
| 容器里没有 sh | 所有 `kubectl exec ... sh -c` 都用不了 | 很少见，systemd 镜像一般都有 sh。说明当前方案需要调整 |
| B 或容器的架构是 aarch64 | Go 默认会编出 amd64 | 设置 `GOARCH=arm64` |
| `cgo_files` 大于 0，或者有 `cgo_deps` | `CGO_ENABLED=0` 编不了 | 列为风险：需要在和容器 libc 一致的环境里编译（容器的 `libc` 一行会显示是 glibc 还是 musl） |
| A 的 python3 小版本和容器的 `python3_version` 不同 | A 上的语法检查不完全可信 | 建议在 A 上装同版本的 Python 建 venv |
| go.mod 要求的 Go 版本高于 A 上的 go | 编译会失败，或者要自动下载新的工具链 | 升级 A 上的 Go |
| `replicas` 大于 1，或者 SELECTOR 能匹配到多个 Pod | 每个 Pod 都要替换 | deploy.sh 已经会逐个处理，在清单里提醒一句 |
| `container_count` 大于 1 | kubectl exec 需要指定容器 | 设置 CONTAINER 变量 |
| unit 里的 User= 不是 root | 新写入的文件要对这个用户可读、可执行 | 提醒检查文件权限 |
| repo 里有 `*.service` 文件 | 可以和 Pod 内的 unit 对照 | ExecStart 或路径不一致时要指出来 |
| repo 里已有 deploy.sh，或者已有 deploy skill（`.agents/skills/*-ops`、`deploy-*`，`.claude/skills/` 下同名） | 和生成的 skill 功能重复 | 指出差异。旧版生成的 `deploy-<服务名>` 在重新生成时会迁移成 `<服务名>-ops` |
| AGENTS.md、CLAUDE.md 这类 Agent 指令文件里写了部署方式 | 可能和生成的运维 skill 冲突 | 在“风险”里指出，由用户决定要不要改。本插件不修改这些文件 |
| A 不是 Linux（`probe_local.sh` 的 `os` 显示 Darwin、MINGW 等） | 本插件只支持 Linux，其他系统上的工具差异没有处理 | 列为 ⚠️（不阻塞生成，但不保证能跑通）：建议换到 Linux 机器，或者在 Linux 虚拟机 / WSL2 里运行 Agent |
| repo 里找不到表名线索（`repo_table_refs: none`，没有 `sql_files`、`db_drivers`） | 本服务不涉及数据库 | `DB_TABLES` 写 `[]`，清单里写“本服务不涉及数据库”。生成的 skill 里不会有数据库内容 |
| 库里有表名像本服务（例如带服务名前缀），但 repo 里没有引用 | 可能是废弃的表，也可能是别的服务的表 | 不放进 `DB_TABLES`，在提问里列出来让用户确认 |
| `db_login: FAILED` 或 `my_cnf: MISSING` | 生成的 skill 用不了数据库命令 | ⚠️，给出第 4 节第 4 项的配置步骤；数据库字段照常写（表名可以从 repo 推断时），生成后用户配好即可使用 |
| 账号没有 `INSERT` / `DELETE` / `DROP` 权限 | mock 和重置会失败，只读查询正常 | ⚠️，说明缺哪些权限，由用户找 DBA 处理 |
| 其他服务的表有外键指向本服务的表（`fk:` 行） | 重置本服务的表会让对方的数据失去关联 | 列为风险 |
| repo 里没有种子数据或 mock 的 SQL 文件 | `db-reset` 只能清空，`db-mock` 没有现成文件 | ⚠️，建议在 repo 里建 `db/seed.sql` 和 `db/mock/`（只写本服务的表） |
| SSH 连接失败 | B 的部分全部无法探查 | 免密登录列为第一个 ⛔；B 的部分标 ❔，其余照常完成；`target.json` 的 `status` 写 `blocked` |

## 6. 验证步骤（放在清单末尾）

```bash
ssh <B> hostname                         # 免密登录正常
ssh <B> kubectl get nodes                # B 上 kubectl 免 sudo 可用
zsh -c 'echo $PAGER; go version'         # 非交互 shell 能读到环境变量和 Go（按用户的 shell 调整）
D=.agents/skills/<服务名>-ops/scripts/deploy.sh
$D status                                # 能找到 Pod，容器内的服务正常
$D go && $D logs 50                      # 完整走一遍部署（Python 项目用 py）
$D db-tables                             # 用到数据库时：能连上库，本服务的表都在
```
