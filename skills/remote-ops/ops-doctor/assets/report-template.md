# 诊断输出格式

诊断产出两份东西：写进 `.remote-ops/audit.md` 的完整清单，以及回复给用户的摘要。读者先看摘要，知道能不能进入下一步、自己要做什么；要细节时再打开清单。

## 写法

- **称呼**：用真实主机名，本机写 hostname，节点写 k3s 节点的 hostname；SSH 不通时用 SSH 别名或用户给的地址。全文不出现“A”“B”代称。
- **状态**：`阻塞`（不修就无法部署）、`建议`（不影响部署）、`就绪`、`未探查`（写明原因）。
- **每个要用户动手的项 = 标题 + 一段话 + 命令**。标题写成要做的动作，如“在 k3s-node-2 的 ~/.bashrc 第 1 行导出 KUBECONFIG”；正文一段，写原因和关键报错；随后给修复命令和验证命令，填真实 IP、用户、路径和版本号，并写明预期输出。
- **就绪项一行带过**。没有内容的节写 `无 — 已检查：…`，章节标题保留，方便前后两次诊断对比。
- 使用用户的提问语言，替换全部 `{…}`，不留 `<占位符>`。

## 摘要：回复给用户

最多一屏，照这个示例写：

```markdown
**阻塞** — dev-01 → k3s-node-2 还差 1 步：ops 用户不能免 sudo 执行 kubectl。完整清单已写入 `.remote-ops/audit.md`。

目标：k3s-node-2（ssh `b`，192.168.107.2）· `app` / `app=myapp`，2 个副本 · `myapp.service` · Go，部署到 `/usr/local/bin/myapp`（overlay，临时）

**[阻塞] 在 k3s-node-2 的 ~/.bashrc 第 1 行导出 KUBECONFIG**
k3s 的 kubectl 没设 `KUBECONFIG` 时只读 root 专用的 `/etc/rancher/k3s/k3s.yaml`，报 permission denied；`~/.kube/config` 已就绪，只是没有导出。必须写在第 1 行，因为 Ubuntu 默认的 `.bashrc` 在非交互 shell 下会提前 return。

    ssh b 'grep -q KUBECONFIG ~/.bashrc || sed -i "1i export KUBECONFIG=\$HOME/.kube/config  # remote-ops" ~/.bashrc'
    ssh b 'kubectl get nodes'    # 预期：k3s-node-2   Ready

建议（不影响部署，验证命令见清单第 2 节）：
- 部署路径在 overlay 上，Pod 重建后会回到镜像版本：重建后重新部署，代码稳定后打进镜像
- 日志里的版本号是 `image`，部署后无法确认替换成功：构建时加 `-ldflags "-X main.version=<git hash>"`
- 副本数 2，发布期间两个副本可能短暂不一致：部署后确认两个副本输出同一版本号
- k3s 不受 systemd 管理，节点重启后可能不会自动恢复：重启后执行 `ssh b 'pgrep -af "k3s server"'`

下一步：执行上面的修复，然后说“重新检查部署环境”。
```

“目标”一行始终保留，方便用户确认诊断找对了 Pod 和服务。结论为 `**就绪**` 时去掉阻塞项一段，下一步写“对 Agent 说‘为这个 repo 生成运维 skill’”。

## 清单：写入 .remote-ops/audit.md

```markdown
# {本机名} → {节点名} 远程部署环境诊断

> {日期} · {本机名} → {节点名}，SSH 别名 `{SSH_HOST}`，{节点 IP} · 目标：`{NS}` / `{SELECTOR}` / `{SERVICE}`
> **结论：** {阻塞 — 还有 N 个阻塞项 ｜ 就绪 — 可以生成运维 skill}，另有 {M} 条建议
> 相对上次（{上次日期}）：{已修复 …；新增 …；无变化 ｜ 首次诊断}

## 1. 阻塞项

按修复顺序排列，与第 2 节连续编号。

**#1 [阻塞] {要做的动作}** — {主机或 Pod}
{原因和关键报错，一段话}
- 修复：`{命令}`
- 验证：`{命令}` → 预期 {输出}

## 2. 建议与风险

按收益排序，只列本次确实探查到的，如部署路径在 overlay 上、cgo、多副本、unit 的 `User=` 非 root。

**#2 [建议] {要做的动作}** — {不做的影响}
- 修复：`{命令}` 或 {做法}
- 验证：`{命令}` → 预期 {输出}

## 3. 现状

| 项 | 值 |
|---|---|
| repo | {语言}，入口 `{GO_PKG 或 PY_SRC}`，{repo 中的 unit、Dockerfile、已有部署脚本} |
| {本机名} | {系统}，shell {zsh/bash}，{Go / Python 版本} |
| {节点名} | {系统}，{架构}，{k3s 版本}，登录用户 {user} |
| 目标服务 | PID 1 = {systemd}，ExecStart = `{…}`，部署路径 `{…}` 位于 {卷 / overlay}，{持久 / 临时}，副本数 {n} |
| 数据库 | {访问路径（宿主机 / Pod 内，地址与取密方式）} `{库名}`，本服务的表 {表名，注明已实查或未实查，及已排除的迁移元表 ｜ 不涉及} |

## 4. 检查明细

| 范围 | 状态 | 已检查 |
|---|---|---|
| {本机名}：命令行工具 | {就绪} | {ssh 9.6、git 2.43、go 1.22 …；缺失的写“缺 jq，见 #2”} |
| {本机名}：SSH 与 shell 环境 | {就绪} | {别名配置、非交互 shell 的环境变量、分页器} |
| {节点名}：免密登录、kubectl、k3s | {阻塞} | {见 #1} |
| 目标 Pod 与服务 | {就绪} | {副本数、PID 1、unit 是否与 repo 一致、部署路径权限、容器工具、监听端口} |
| 数据库 | {就绪 ｜ 建议 ｜ 不涉及} | {登录、写权限、mysqldump、种子与 mock 文件} |

## 5. 交接给 ops-skill-gen

已写入 `.remote-ops/target.json`，`status` = `{ready | blocked}`。

| 字段 | 值 |
|---|---|
| SSH_HOST / B_NAME | {…} |
| NS / SELECTOR / CONTAINER | {…} |
| SERVICE | {…} |
| LANG | {…} |
| REMOTE_BIN + GO_PKG 或 REMOTE_SRC + PY_SRC | {…} |
| GOARCH / PERSISTENT | {…} |
| API_PORT | {…} |
| DB_VIA / DB_HOST / DB_USER / DB_PASS_CMD | {…，不涉及数据库写“无”} |
| DB_NAME / DB_TABLES / DB_TABLES_VERIFIED | {…，不涉及数据库写“无”} |
| DB_SEED / DB_MOCK_DIR | {…} |

{没探查到、因此没写入的字段及原因}

## 6. 下一步

最多 3 条，按执行顺序：

1. {修复 #1，或执行验证命令}
2. {…}
3. {ready：对 Agent 说“为这个 repo 生成运维 skill”；blocked：修复后重新诊断}
```
