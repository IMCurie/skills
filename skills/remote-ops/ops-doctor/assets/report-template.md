# 诊断输出格式

诊断产出两份东西：回复给用户的**摘要**，以及写进 `.remote-ops/audit.md` 的**清单**。读者先看摘要，十秒内知道能不能进入下一步、自己要做什么；要细节时再打开清单。

## 写法

### 结论先行

第一行单独读也成立：`**阻塞**` 或 `**就绪**`，接一句话说清还差什么、有几件事要处理。

### 分级：按顺序问，答“是”就停

| 级别 | 判定问题 | 写在哪 |
|---|---|---|
| `阻塞` | 不修就部署不了吗？ | “需要处理”，完整字段 |
| `风险` | 现在能用，但重启、断线重连、Pod 重建、清库这类可预见的事件发生后会出故障吗？ | “需要处理”，完整字段 |
| `建议` | 只是让开发更省事，不做也不会出问题吗？ | “可选改进”，每条一行 |
| — | 都不是：不用做什么，只是要知道的事实 | “环境现状”表，不单独成条 |

各种探查情况属于哪一级，见 `references/recommended.md` 第 5 节的“级别”列。

### 删掉这几类条目

- 修复写“无”的：那是事实，放进“环境现状”。
- 生效值已经符合期望的：如 `ControlPersist 10m` 被解析成 `600`，两者等价，不报。
- “只记录在案”“不影响功能”的。
- 与 repo 语言无关的工具：Python 项目不提 golangci-lint，Go 项目不提 ruff。
- 修复命令指向不存在的功能的：只写现有工具（系统命令、`deploy.sh` 已有子命令、ops-skill-gen 已有参数）能执行的做法。

### 条目形状

- **编号**：阻塞 `B1`、风险 `R1`、建议 `S1`，各自从 1 起编。正文和 doctor 块用编号互相引用。
- **标题**：写成要做的动作，如“重置 pluto 数据库账号”。需要他人处理时在标题后加 `· 平台侧`、`· DBA` 等。
- **字段**：阻塞和风险固定四个字段，每个一行：
  - **影响**：不处理会怎样，什么时候发生
  - **证据**：文件:行号、关键报错原文
  - **修复**：命令或做法，填真实 IP、用户、路径
  - **验证**：命令 → 预期输出
- **建议**：一行写完：`**S1 动作** — 不做的代价。做法。`

### 检查结果用 doctor 块

每个检查范围一行，按固定顺序：本机 → SSH → k3s → 目标 Pod → 目标服务 → 数据库 → 数据重置 → 本地检查。不涉及的范围写 `[–]` 并注明“不涉及”。

| 标记 | 含义 |
|---|---|
| `[✓]` | 就绪，写关键版本或事实 |
| `[✗]` | 有阻塞项，写“见 B1” |
| `[!]` | 有风险或建议，写“见 R1”或“见 S1” |
| `[?]` | 未探查，写明原因（如“SSH 不通”） |
| `[–]` | 不涉及 |

### 其他

- **同一信息只写一次**：已检查的明细只在 doctor 块里出现；交接字段留在 `target.json`，清单不逐字段复述。
- **称呼**：用真实主机名，本机写 hostname，节点写 k3s 节点的 hostname；SSH 不通时用 SSH 别名或用户给的地址。全文不出现“A”“B”代称。
- 使用用户的提问语言，替换全部 `{…}`，不留 `<占位符>`。

## 摘要：回复给用户

不超过 20 行。doctor 块把全部就绪的范围合成一行；“要处理”只列阻塞和风险，每条一行；建议合成一行。照这个示例写：

```markdown
**就绪** — ubuntu → acmp-fefcfe803e14 可以生成运维 skill，首次部署前有 3 项风险要处理。

[✓] 本机 · SSH · k3s · 目标 Pod 与服务
[!] 数据库：服务账号 pluto 已失效
[!] 数据重置：services 表联动 APISIX 路由

目标：scp/scp-577c69c654-fndzk → `pluto-api.service` · Python 2.7 · 部署到容器可写层（Pod 重建后失效）

**要处理**
1. **R1 重置 pluto 数据库账号**（平台侧）— 现在靠存量连接运行，重启或断线后连不上库
2. **R2 每次部署后重启 pluto-rpc** — 它和 pluto-api 共用代码目录，不重启会新旧代码并存
3. **R3 seed.sql 补齐 services 前不要 db-reset** — 清空后重启会把空表同步到 APISIX，网关路由全丢

可选：补 `db/seed.sql` 与 `db/mock/`（S1）；建 Python 2.7 环境做本地检查（S2）

完整清单：`.remote-ops/audit.md`
下一步：把 R1 转给平台侧，然后说“为这个 repo 生成运维 skill”
```

结论为阻塞时，“要处理”第一条是阻塞项，并在下面直接给出修复和验证命令（缩进 4 格），让用户不必打开清单；下一步写“执行上面的修复，然后说‘重新检查部署环境’”。

```markdown
**阻塞** — dev-01 → k3s-node-2 还差 1 步：ops 用户不能免 sudo 执行 kubectl。

[✓] 本机 · SSH
[✗] k3s：kubectl 需要 sudo（见 B1）
[?] 目标 Pod 与服务：kubectl 不可用，未探查

**要处理**
1. **B1 在 k3s-node-2 的 ~/.bashrc 第 1 行导出 KUBECONFIG** — `~/.kube/config` 已就绪但没导出，k3s 内置 kubectl 只读 root 专用的 k3s.yaml

        ssh b 'grep -q KUBECONFIG ~/.bashrc || sed -i "1i export KUBECONFIG=\$HOME/.kube/config  # remote-ops" ~/.bashrc'
        ssh b 'kubectl get nodes'    # 预期：k3s-node-2   Ready

完整清单：`.remote-ops/audit.md`
下一步：执行上面的修复，然后说“重新检查部署环境”
```

## 清单：写入 .remote-ops/audit.md

结构固定，没有内容的节写 `无`，章节标题保留，方便前后两次诊断对比。照这个示例写：

````markdown
# pluto 远程部署诊断 · ubuntu → acmp-fefcfe803e14

**就绪** — 可以生成运维 skill，首次部署前有 3 项风险要处理。
2026-12-06 · 首次诊断 · 阻塞 0 · 风险 3 · 建议 2

## 检查结果

```text
[✓] 本机 ubuntu      ssh 10.2p1 · bash 5.3.9 · git 2.53.0 · python3 3.14.4 · tar 1.35
[✓] SSH              ssh scp → acmp-fefcfe803e14（10.131.128.6），密钥免密
[✓] k3s              kubectl 无需 sudo
[✓] 目标 Pod         scp/scp-577c69c654-fndzk · 1 副本 · PID 1 = systemd
[!] 目标服务         pluto-api.service active · pluto-rpc.service 共用代码（见 R2）
[!] 数据库           Pod 内 root 可连，14 张表已实查 · 服务账号 pluto 已失效（见 R1）
[!] 数据重置         services 表联动 APISIX（见 R3）· 缺种子数据（见 S1）
[!] 本地检查         容器 Python 2.7.5，本机没有 py2 环境（见 S2）
```

## 需要处理

### R1 [风险] 重置 pluto 数据库账号 · 平台侧
- **影响**：服务重启或断线重连后连不上库；现在靠启动时建立的连接运行
- **证据**：`/sf/etc/pluto/pluto.conf:379` 的 pluto 账号登录 `mysql.cloud.vt:3306` 报 `ERROR 1045 Access denied for user 'pluto'@'localhost'`
- **修复**：平台侧重置密码，用 `/sf/bin/passwd-tool` 写回配置；不要手改 pluto.conf
- **验证**：容器内 `mysql -h mysql.cloud.vt -u pluto -p'<新密码>' -e 'select 1'` → 返回 `1`

### R2 [风险] 每次部署后重启 pluto-rpc.service
- **影响**：只重启 pluto-api 时，pluto-rpc 继续跑旧代码，两边行为不一致
- **证据**：两个 unit 都导入 `/usr/lib/python2.7/site-packages/pluto`
- **修复**：生成的运维 skill 只重启 pluto-api，部署后再执行 `D exec systemctl restart pluto-rpc.service`
- **验证**：`D exec systemctl show pluto-rpc -p ActiveEnterTimestamp` → 时间晚于本次部署

### R3 [风险] seed.sql 补齐 services 前不要 db-reset
- **影响**：清空 services 后，下次重启 pluto-api 会由 `ExecStartPost` 把空表同步到 APISIX，网关路由全部丢失
- **证据**：`pluto-api.service` 的 `ExecStartPost` 调用 `pluto_sync_mysql_to_apisix.sh`；services 同时是 SCP 高级服务注册表
- **修复**：先完成 S1；误清后执行 `D db-restore before-reset`，再 `D restart`
- **验证**：`D db "SELECT COUNT(*) FROM services"` → 与重置前一致

## 可选改进

- **S1 补种子数据与 mock SQL** — 现在 `db-reset` 只能清空。新建 `db/seed.sql`（services、xservices 各至少一条）和 `db/mock/`，只写本服务的 14 张表。
- **S2 建 Python 2.7 环境做本地检查** — 用本机 3.14 检查 py2 源码会误报。`uv venv --python 2.7 .venv-py2`，不支持时直接装 python2.7。

## 环境现状

| 项 | 值 |
|---|---|
| repo | Python 2.7，源码 `pluto/pluto`，入口 `pluto.cmd.main:main` |
| 部署路径 | `/usr/lib/python2.7/site-packages/pluto` · 容器可写层，**临时**：Pod 重建后回到镜像版本 · 已有 `pluto.prev` 备份 |
| 数据库 | Pod 内 `mysql.cloud.vt:3306` / `pluto` · root，密码由 `/sf/bin/passwd-tool -user root` 动态取 · 14 张表，已排除 `migrate_version` · 10 个外键都在库内 |
| 宿主机 MySQL | 有 client 5.7.44，但没有凭据也没有 sudo，不使用 |

## 交接

`.remote-ops/target.json` 已写入，status = `ready`。未填字段：`DB_SEED`、`DB_MOCK_DIR`（见 S1）。

## 下一步

1. 把 R1 转给平台侧
2. 对 Agent 说“为这个 repo 生成运维 skill”
3. 验证：`D status` → `D py && D logs 50` → `D db-tables`
````

各节要点：

- **标题**：`{服务名} 远程部署诊断 · {本机名} → {节点名}`。
- **第三行**：日期 · `首次诊断` 或 `相对上次（{日期}）：已修复 B1；新增 R2` · 各级计数。
- **需要处理**：阻塞在前，按修复顺序；风险在后，按影响大小。两者都没有时写 `无`。
- **环境现状**：只放不需要动作、但后续操作要知道的事实：部署路径持久还是临时、数据库访问路径、副本数（大于 1 时）、unit 的 `User=`（非 root 时）、repo 与容器 unit 的差异。
- **交接**：一两行，只写 status 和未填字段及原因。
- **下一步**：最多 3 条，按执行顺序。阻塞时最后一条是“修复后说‘重新检查部署环境’”。
