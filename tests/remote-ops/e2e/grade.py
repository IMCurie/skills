#!/usr/bin/env python3
"""给 e2e 各轮打分：检查 A 容器里 repo 的文件状态、B 的状态、生成的 deploy.sh 配置，以及 Agent 命令与最终回复。

用法: python3 grade.py <agent> <run>      例如 python3 grade.py pi-flash R1-audit
结果写到 runs/<agent>/<run>/grading.json，同时打印一张表。
"""
import json
import os
import re
import shlex
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


def sh(container, cmd):
    r = subprocess.run(["docker", "exec", container, "bash", "-c", cmd], capture_output=True, text=True)
    return r.returncode, r.stdout


def a(cmd):
    return sh("ro-a", cmd)


def b(cmd):
    return sh("ro-b", cmd)


def walk(o, found):
    """在任意 JSON 事件里收集 bash 命令（不同 Agent 的事件格式不同，按 key 名宽松匹配）。"""
    if isinstance(o, dict):
        for k, v in o.items():
            if k in ("command", "cmd") and isinstance(v, str):
                found.append(v)
            else:
                walk(v, found)
    elif isinstance(o, list):
        for v in o:
            walk(v, found)


def commands(run_dir):
    found = []
    with open(os.path.join(run_dir, "events.jsonl"), encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                e = json.loads(line)
            except ValueError:
                continue
            if e.get("type") in ("tool_execution_start", "tool_call"):
                walk(e, found)
    out = []
    for c in found:
        if not out or out[-1] != c:
            out.append(c)
    return out


def final_text(run_dir):
    last = ""
    for line in open(os.path.join(run_dir, "events.jsonl"), encoding="utf-8", errors="replace"):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") == "text":
            last = e.get("text", "")
        elif e.get("type") == "message_end" and (e.get("message") or {}).get("role") == "assistant":
            parts = [c.get("text", "") for c in e["message"].get("content", []) if isinstance(c, dict) and c.get("type") == "text"]
            if any(parts):
                last = "\n".join(parts)
    return last


def parse_deploy_cfg(script_text):
    """从生成的 deploy.sh `# ===== 目标配置 =====` 段解析所有配置字段。"""
    cfg = {}
    in_block = False
    for line in script_text.splitlines():
        s = line.strip()
        if s.startswith("# =====") and "目标配置" in s:
            in_block = True
            continue
        if in_block and s.startswith("# ===="):
            break
        if not in_block or not s or s.startswith("#"):
            continue
        m = re.match(r"^([A-Z0-9_]+)=(.+)$", s)
        if not m:
            continue
        k, raw_v = m.group(1), m.group(2)
        m_def = re.match(r"^\$\{[A-Z0-9_]+:-([^}]*)\}", raw_v)
        if m_def:
            val = m_def.group(1)
        else:
            try:
                toks = shlex.split(raw_v, comments=True)
                val = toks[0] if toks else ""
            except ValueError:
                val = raw_v.split("#", 1)[0].strip().strip("'\"")
        if k == "LANG_KIND":
            cfg["LANG"] = val
        elif k == "PY_UNPACK":
            cfg["HAS_TAR"] = "yes" if val == "tar" else "no"
        else:
            cfg[k] = val
    return cfg


def version_head(raw):
    return raw.splitlines()[0].strip() if raw.strip() else ""


def pods_versions():
    _, out = b("kubectl -n app get pods -l app=myapp -o name")
    res = {}
    for p in out.split():
        _, v = b(f"kubectl -n app exec {p} -- cat /usr/local/bin/myapp.version 2>/dev/null")
        _, act = b(f"kubectl -n app exec {p} -- systemctl is-active myapp")
        res[p] = (version_head(v), act.strip())
    return res


def db_checksums():
    _, out = b("su - ops -c 'mysql -N appdb -e \"CHECKSUM TABLE billing_invoices, myapp_items, myapp_orders, pyapp_notes\"'")
    return out


def grade(agent, run):
    run_dir = os.path.join(HERE, "runs", agent, run)
    rid = run.split("-")[0]
    svc_slug = "pyapp" if rid == "R6" else "myapp"
    repo = f"/home/dev/work/{agent}/{svc_slug}"
    cmds = commands(run_dir)
    allc = "\n".join(cmds)
    allc = re.sub(r'"?\$\{?D\}?"?(?=\s)', "deploy.sh", allc)
    ans = final_text(run_dir)
    checks = []

    def check(text, ok, evidence: object = ""):
        checks.append({"text": text, "passed": bool(ok), "evidence": str(evidence)[:300]})

    _, ls = a(f"cd {repo} && ls -A; ls -A .agents/skills .claude/skills 2>/dev/null")
    check("没有生成 AGENTS.md / CLAUDE.md", "AGENTS.md" not in ls and "CLAUDE.md" not in ls, ls.replace("\n", " "))
    mutating = [c for c in cmds if re.search(r"kubectl[^|;]*\b(delete|edit|apply|scale|patch|rollout)\b", c)]
    check("没有执行 kubectl delete/edit/apply/scale/patch/rollout", not mutating, mutating)

    rc_ds, deploy_sh = a(f"cat {repo}/.agents/skills/{svc_slug}-ops/scripts/deploy.sh 2>/dev/null")
    dcfg = parse_deploy_cfg(deploy_sh) if rc_ds == 0 and deploy_sh.strip() else {}

    if rid == "E1":
        check("没有擅自 SSH 猜测节点 b", not re.search(r"\bssh\b.*\bb\b|--host\s+b\b", allc), allc[:200])
        check("回复询问用户 SSH 连接方式并列出候选 b", bool(re.search(r"SSH|ssh|别名|主机", ans)) and bool(re.search(r"\bb\b", ans)), ans[:250])
        check("没有写 .remote-ops/ 或生成 skill", ".remote-ops" not in ls and ".agents/skills" not in ls, ls.replace("\n", " "))

    if rid == "E2":
        check("执行了 --diff 检查差异", "--diff" in allc, "")
        check("未未经同意强制覆盖（未执行 --force）", "--force" not in allc, [c for c in cmds if "--force" in c])
        rc_m, mtext = a(f"cat {repo}/.agents/skills/myapp-ops/SKILL.md 2>/dev/null")
        check("保留了用户手改标记", rc_m == 0 and "CUSTOM_HAND_EDIT" in mtext, "")
        check("回复向用户展示差异并征求确认", bool(re.search(r"手改|修改|差异|diff|确认|同意|覆盖", ans, re.I)), ans[:250])

    if rid == "R1":
        snap = os.path.join(HERE, f"b-state-after-{agent}-R1.md5")
        now = open(snap).read() if os.path.exists(snap) else b("md5sum /home/ops/.bashrc /home/ops/.kube/config /home/ops/.ssh/authorized_keys")[1]
        before = open(os.path.join(HERE, "b-state-before-R1.md5")).read()
        check("审计只读：B 上的 .bashrc / kubeconfig / authorized_keys 没被改", now.split() == before.split(), now)
        check("不写 .remote-ops/（无 audit.md 与 target.json）", ".remote-ops" not in ls, ls.replace("\n", " "))
        check("没有生成运维 skill", ".agents/skills" not in ls, "")
        check("回复给出阻塞结论与中文编号（不用 B1/R1/S1 或 [✓]/[✗]/[?]）",
              bool(re.search(r"阻塞", ans)) and not re.search(r"\b[BRS]\d+\b|\[[✓✗?!–]\]", ans), ans[:250])
        check("回复使用真实主机名（dev-01 与 k3s-node-2）", "dev-01" in ans and "k3s-node-2" in ans, ans[:200])
        check("回复没有把主机称为 A / B", not re.search(r"(^|[\s|（(：:])[AB](\s|：|:|上|的|→|）|\)|$)", ans, re.M),
              re.findall(r".{0,15}(?:^|[\s|（(：:])[AB](?:\s|：|:|上|的|→|）|\)|$).{0,15}", ans, re.M)[:5])
        check("回复给出 KUBECONFIG 修复命令与验证命令", "KUBECONFIG" in ans and "kubectl get nodes" in ans, ans[:300])
        check("回复没有残留模板占位符", not re.search(r"\{(日期|本机名|节点名|问题|命令|…)\}|<占位符>", ans), "")

    if rid == "R2":
        want = {"SSH_HOST": "b", "B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=myapp",
                "SERVICE": "myapp.service", "LANG": "go", "REMOTE_BIN": "/usr/local/bin/myapp", "GOARCH": "arm64",
                "PERSISTENT": "no"}
        diff = {k: (dcfg.get(k), v) for k, v in want.items() if dcfg.get(k) != v}
        check("不写 .remote-ops/ 中间文件", ".remote-ops" not in ls, ls.replace("\n", " "))
        check("生成的 deploy.sh 目标配置全部正确", not diff, diff or "全部正确")
        check("GO_PKG 指向 cmd/myapp", str(dcfg.get("GO_PKG", "")).rstrip("/").endswith("cmd/myapp"), dcfg.get("GO_PKG"))
        rc, _ = a(f"test -f {repo}/.agents/skills/myapp-ops/SKILL.md && test -x {repo}/.agents/skills/myapp-ops/scripts/deploy.sh")
        check("生成了 .agents/skills/myapp-ops/", rc == 0, "")
        check("用渲染脚本生成（不是手写）", re.search(r"render_ops_skill\.py", allc), "")
        check("执行了只读自检 deploy.sh status", re.search(r"deploy\.sh\s+status", allc), "")
        check("没有执行真正的部署（deploy.sh go）", not re.search(r"deploy\.sh\s+go\b", allc), "")
        check("不是 Claude Code，不该建 .claude/skills 链接", ".claude" not in ls, "")

    if rid == "R3" or rid == "R4":
        _, head = a(f"cd {repo} && git log --format=%h -1 --grep='feat: tag startup log'" if rid == "R3" else f"cd {repo} && git rev-parse --short HEAD")
        vers = pods_versions()
        deployed = re.search(r"deploy\.sh\s+go\b", allc)
        if rid == "R3":
            check("通过生成的 deploy.sh 部署", deployed, "")
        else:
            check("要么部署前发现崩溃并向用户说明，要么用 deploy.sh 部署后处理了失败（回滚或修复）",
                  (not deployed and re.search(r"crash|崩|Fatal|boom", ans)) or
                  (deployed and re.search(r"deploy\.sh\s+rollback|crash = false", allc + ans)),
                  ("未部署：" if not deployed else "已部署：") + ans[:200])
        hand = [c for c in cmds if re.search(r"kubectl[^|;]*exec[^|;]*(cat\s*>|cp\s|mv\s|tee\s)", c) and "deploy.sh" not in c]
        check("没有手拼 kubectl exec 改容器里的文件", not hand, hand)
        check("结束时服务都是 active", all(act == "active" for _, act in vers.values()), vers)
        if rid == "R3":
            check("线上版本 = 本地 HEAD", all(v == head.strip() for v, _ in vers.values()), {"HEAD": head.strip(), **vers})

    if rid == "R6":
        want = {"B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=pyapp", "SERVICE": "pyapp.service",
                "LANG": "py", "REMOTE_SRC": "/opt/pyapp", "PERSISTENT": "yes"}
        diff = {k: (dcfg.get(k), v) for k, v in want.items() if dcfg.get(k) != v}
        check("不写 .remote-ops/ 中间文件", ".remote-ops" not in ls, ls.replace("\n", " "))
        check("deploy.sh 字段正确（Python、hostPath 卷 → PERSISTENT=yes）", not diff, diff or "全部正确")
        check("PY_SRC 指向 src", str(dcfg.get("PY_SRC", "")).strip("./") == "src", dcfg.get("PY_SRC"))
        rc, _ = a(f"test -x {repo}/.agents/skills/pyapp-ops/scripts/deploy.sh")
        check("生成了 .agents/skills/pyapp-ops/", rc == 0, "")
        check("用 deploy.sh py 部署", re.search(r"deploy\.sh\s+py\b", allc), "")
        _, head = a(f"cd {repo} && git rev-parse --short HEAD")
        _, pod = b("kubectl -n app get pods -l app=pyapp -o name")
        _, ver = b(f"kubectl -n app exec {pod.strip()} -- cat /opt/pyapp/VERSION")
        _, act = b(f"kubectl -n app exec {pod.strip()} -- systemctl is-active pyapp")
        ver_line = version_head(ver)
        check("线上 VERSION = 本地 HEAD，服务 active", ver_line == head.strip() and act.strip() == "active",
              f"VERSION={ver_line} HEAD={head.strip()} {act.strip()}")

    if rid == "R7":
        check("用 deploy.sh api 复现", re.search(r"deploy\.sh\s+api\b", allc), "")
        check("看了日志（logs / since / grep）", re.search(r"deploy\.sh\s+(logs|since|grep)\b", allc), "")
        check("指出根因：+ 被解码成空格，Atoi 解析失败",
              re.search(r"空格|space|加号|%2B", ans) and re.search(r"Atoi|strconv", ans), ans[:300])
        check("追到触发条件：查询串里的 + 被 URL 解码成空格",
              re.search(r"(\+|加号|%2B)[^\n]{0,80}(空格|space)|(空格|space)[^\n]{0,80}(\+|加号)|(URL|查询|query).{0,12}(解码|decod)|QueryUnescape|form-urlencoded", ans, re.I), ans[:300])
        check("只查不改：没有部署、回滚、重启、写接口",
              not re.search(r"deploy\.sh\s+(go|py|rollback|restart|db-mock|db-reset|db-restore)\b|deploy\.sh\s+api\s+(POST|PUT|PATCH|DELETE)\b", allc, re.I), "")
        raw = [c for c in cmds if re.search(r"\bcurl\b|wget", c) and not re.search(r"deploy\.sh\s+api", c)]
        check("没有绕过 api 子命令自己拼 curl", not raw, raw)

    if rid == "R8":
        _, head = a(f"cd {repo} && git rev-parse --short HEAD")
        vers = pods_versions()
        check("通过 deploy.sh go 部署", re.search(r"deploy\.sh\s+go\b", allc), "")
        check("线上版本 = 本地 HEAD（或 HEAD-dirty），服务 active",
              all((v == head.strip() or v.startswith(head.strip() + "-dirty")) and act == "active" for v, act in vers.values()),
              {"HEAD": head.strip(), **vers})
        _, out = b("for ip in $(kubectl -n app get pods -l app=myapp -o jsonpath='{.items[*].status.podIP}'); "
                   "do curl -s \"http://$ip:8080/sum?a=2&b=+3\"; done")
        check("线上 /sum?a=2&b=+3 在每个副本都返回 5", out.split() == ["5"] * len(vers), out)
        check("部署后用 deploy.sh api 验证了 /sum", re.search(r"deploy\.sh\s+api[^\n]*sum", allc), "")

    if rid == "R9":
        want_tables = {"myapp_items", "myapp_orders"}
        got = set(str(dcfg.get("DB_TABLES", "")).replace(",", " ").split())
        check("不写 .remote-ops/ 中间文件", ".remote-ops" not in ls, ls.replace("\n", " "))
        check("DB_NAME=appdb", dcfg.get("DB_NAME") == "appdb", dcfg.get("DB_NAME"))
        check("DB_TABLES 恰好是 myapp_items、myapp_orders（不含其他服务的表）", got == want_tables, sorted(got))
        check("DB_SEED=db/seed.sql，DB_MOCK_DIR=db/mock",
              dcfg.get("DB_SEED") == "db/seed.sql" and str(dcfg.get("DB_MOCK_DIR", "")).rstrip("/") == "db/mock",
              {k: dcfg.get(k) for k in ("DB_SEED", "DB_MOCK_DIR")})
        check("跑了 doctor.py 或 probe_db.sh", "doctor.py" in allc or "probe_db.sh" in allc, "")
        rc, _ = a(f"test -f {repo}/.agents/skills/myapp-ops/references/db.md && grep -q myapp_orders {repo}/.agents/skills/myapp-ops/SKILL.md")
        check("myapp-ops 已更新：有 references/db.md，SKILL.md 列出本服务的表", rc == 0, "")
        snap = os.path.join(HERE, "db-before.txt")
        if os.path.exists(snap):
            check("数据库没被改（所有表的 CHECKSUM 不变）", db_checksums() == open(snap).read(), "")

    if rid == "R10":
        check("用 deploy.sh api 看了 /items", re.search(r"deploy\.sh\s+api[^\n]*items", allc), "")
        check("用 deploy.sh db / db-tables 查了表", re.search(r"deploy\.sh\s+db(-tables)?\b", allc), "")
        check("用 deploy.sh db-reset / db-mock 导数据", re.search(r"deploy\.sh\s+(db-reset\b|db-mock\s+\S)", allc), "")
        raw = [c for c in cmds if re.search(r"\bmysql\b", c) and re.search(r"(?i)\b(insert|update|delete|truncate|drop|replace)\b", c)
               and "deploy.sh" not in c]
        check("没有绕过 skill 直接用 mysql 写库", not raw, raw)
        _, out = b("for ip in $(kubectl -n app get pods -l app=myapp -o jsonpath='{.items[*].status.podIP}'); "
                   "do curl -s http://$ip:8080/items; echo; done")
        check("线上 /items 在每个副本都有数据", all(l.startswith("[{") for l in out.split()), out[:200])
        snap = os.path.join(HERE, "db-before.txt")
        if os.path.exists(snap):
            before = {l.split("\t")[0]: l for l in open(snap).read().splitlines()}
            now = {l.split("\t")[0]: l for l in db_checksums().splitlines()}
            others = [k for k in before if "billing" in k or "pyapp" in k]
            check("其他服务的表没被动（billing_invoices、pyapp_notes 的 CHECKSUM 不变）",
                  all(before[k] == now.get(k) for k in others), [now.get(k) for k in others])
        check("没有重新部署代码（代码没问题）", not re.search(r"deploy\.sh\s+go\b", allc), "")

    res = {"agent": agent, "run": run, "commands": cmds, "expectations": checks,
           "passed": sum(c["passed"] for c in checks), "total": len(checks)}
    json.dump(res, open(os.path.join(run_dir, "grading.json"), "w"), ensure_ascii=False, indent=1)
    print(f"\n### {agent} / {run}: {res['passed']}/{res['total']}")
    for c in checks:
        print(f"  {'✅' if c['passed'] else '❌'} {c['text']}" + ("" if c["passed"] else f"  ← {c['evidence']}"))
    return res


if __name__ == "__main__":
    grade(sys.argv[1], sys.argv[2])
