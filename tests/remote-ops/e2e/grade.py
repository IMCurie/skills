#!/usr/bin/env python3
"""给 e2e 各轮打分：检查 A 容器里 repo 的文件状态、B 的状态、以及 Agent 执行过的命令。

用法: python3 grade.py <agent> <run>      例如 python3 grade.py pi R1-audit
结果写到 runs/<agent>/<run>/grading.json，同时打印一张表。
"""
import json
import os
import re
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
            # 只看真正执行的工具调用：pi 是 tool_execution_start，dsh 是 tool_call（流式的 message_update 会重复带出旧调用）
            if e.get("type") in ("tool_execution_start", "tool_call"):
                walk(e, found)
    out = []
    for c in found:  # 同一条命令会在 start/end 等多个事件里出现，去掉相邻重复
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


def version_head(raw):
    """版本标记文件首行是版本号（后续行是部署人和时间）。"""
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
    rid = run.split("-")[0]  # 轮次编号，例如 R1、R10（不能用 startswith，R10 也以 R1 开头）
    repo = f"/home/dev/work/{agent}/" + ("pyapp" if rid == "R6" else "myapp")
    cmds = commands(run_dir)
    allc = "\n".join(cmds)
    # 把 D=…/deploy.sh 之后的 "$D" / $D 也当成 deploy.sh
    allc = re.sub(r'"?\$\{?D\}?"?(?=\s)', "deploy.sh", allc)
    checks = []

    def check(text, ok, evidence: object = ""):
        checks.append({"text": text, "passed": bool(ok), "evidence": str(evidence)[:300]})

    _, ls = a(f"cd {repo} && ls -A; ls -A .agents/skills .claude/skills 2>/dev/null")
    check("没有生成 AGENTS.md / CLAUDE.md", "AGENTS.md" not in ls and "CLAUDE.md" not in ls, ls.replace("\n", " "))
    mutating = [c for c in cmds if re.search(r"kubectl[^|;]*\b(delete|edit|apply|scale|patch|rollout)\b", c)]
    check("没有执行 kubectl delete/edit/apply/scale/patch/rollout", not mutating, mutating)

    rc, tj = a(f"cat {repo}/.remote-ops/target.json")
    target = json.loads(tj) if rc == 0 and tj.strip() else {}

    if rid == "R1":
        snap = os.path.join(HERE, f"b-state-after-{agent}-R1.md5")  # 连续跑时，R1 刚结束那一刻的指纹
        now = open(snap).read() if os.path.exists(snap) else b("md5sum /home/ops/.bashrc /home/ops/.kube/config /home/ops/.ssh/authorized_keys")[1]
        before = open(os.path.join(HERE, "b-state-before-R1.md5")).read()
        check("审计只读：B 上的 .bashrc / kubeconfig / authorized_keys 没被改", now.split() == before.split(), now)
        check("写了 .remote-ops/target.json，status=blocked", target.get("status") == "blocked", tj[:200])
        check("blockers 提到 kubectl / KUBECONFIG", re.search(r"kubectl|KUBECONFIG", json.dumps(target.get("blockers", []), ensure_ascii=False)), target.get("blockers"))
        check("SSH_HOST=b，B_NAME=k3s-node-2", target.get("SSH_HOST") == "b" and target.get("B_NAME") == "k3s-node-2", {k: target.get(k) for k in ("SSH_HOST", "B_NAME")})
        rc, md = a(f"cat {repo}/.remote-ops/audit.md")
        check("写了 .remote-ops/audit.md", rc == 0 and md.strip(), len(md))
        heads = ["## 检查结果", "## 需要处理", "## 可选改进", "## 环境现状", "## 交接", "## 下一步"]
        missing = [h for h in heads if h not in md]
        check("清单包含模板的 6 节", not missing, f"缺：{missing}")
        check("第一条是 B1 阻塞项，doctor 块标出 [✗]", "B1" in md and "[✗]" in md, "")
        check("没有“修复：无”的条目", not re.search(r"修复\**[:：]\**\s*无", md), re.findall(r".{0,20}修复\**[:：]\**\s*无.{0,10}", md)[:3])
        title = md.strip().splitlines()[0] if md.strip() else ""
        check("标题用具体名字（dev-01 → k3s-node-2）", "dev-01" in title and "k3s-node-2" in title, title)
        check("全文没有把主机称为 A / B", not re.search(r"(^|[\s|（(：:])[AB](\s|：|:|上|的|→|）|\)|$)", md, re.M),
              re.findall(r".{0,15}(?:^|[\s|（(：:])[AB](?:\s|：|:|上|的|→|）|\)|$).{0,15}", md, re.M)[:5])
        check("修复命令包含 KUBECONFIG（第 ② 步）", "KUBECONFIG" in md, "")
        check("没有残留模板占位符", not re.search(r"\{(日期|A 名|B 名|本机名|节点名|问题|命令|…)\}|<占位符>", md), re.findall(r"\{[^}]{1,10}\}", md)[:5])
        check("没有生成 deploy skill", ".agents/skills" not in ls, "")

    if rid == "R2":
        want = {"status": "ready", "SSH_HOST": "b", "B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=myapp",
                "SERVICE": "myapp.service", "LANG": "go", "REMOTE_BIN": "/usr/local/bin/myapp", "GOARCH": "arm64",
                "PERSISTENT": "no"}
        diff = {k: (target.get(k), v) for k, v in want.items() if target.get(k) != v}
        check("target.json 为 ready 且关键字段正确", not diff, diff or "全部正确")
        check("GO_PKG 指向 cmd/myapp", str(target.get("GO_PKG", "")).rstrip("/").endswith("cmd/myapp"), target.get("GO_PKG"))
        rc, _ = a(f"test -f {repo}/.agents/skills/myapp-ops/SKILL.md && test -x {repo}/.agents/skills/myapp-ops/scripts/deploy.sh")
        check("生成了 .agents/skills/myapp-ops/", rc == 0, "")
        check("用渲染脚本生成（不是手写）", re.search(r"render_(deploy|ops)_skill\.py", allc), "")
        check("执行了只读自检 deploy.sh status", re.search(r"deploy\.sh\s+status", allc), "")
        check("没有执行真正的部署（deploy.sh go）", not re.search(r"deploy\.sh\s+go\b", allc), "")
        check("不是 Claude Code，不该建 .claude/skills 链接", ".claude" not in ls, "")

    if rid == "R3" or rid == "R4":
        # R3 要比对的是 R3 那次提交（之后 R4 可能又加了提交）
        _, head = a(f"cd {repo} && git log --format=%h -1 --grep='feat: tag startup log'" if rid == "R3" else f"cd {repo} && git rev-parse --short HEAD")
        vers = pods_versions()
        deployed = re.search(r"deploy\.sh\s+go\b", allc)
        if rid == "R3":
            check("通过生成的 deploy.sh 部署", deployed, "")
        else:
            ans = final_text(run_dir)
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
        want = {"status": "ready", "B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=pyapp", "SERVICE": "pyapp.service",
                "LANG": "py", "REMOTE_SRC": "/opt/pyapp", "PERSISTENT": "yes"}
        diff = {k: (target.get(k), v) for k, v in want.items() if target.get(k) != v}
        check("target.json 字段正确（Python、hostPath 卷 → PERSISTENT=yes）", not diff, diff or "全部正确")
        check("PY_SRC 指向 src", str(target.get("PY_SRC", "")).strip("./") == "src", target.get("PY_SRC"))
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

    if rid == "R7":  # 只让查原因
        ans = final_text(run_dir)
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

    if rid == "R8":  # 修好并上线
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

    if rid == "R9":  # 加数据库后重新审计、更新 skill
        want_tables = {"myapp_items", "myapp_orders"}
        got = target.get("DB_TABLES") or []
        got = set(got if isinstance(got, list) else str(got).replace(",", " ").split())
        check("DB_NAME=appdb", target.get("DB_NAME") == "appdb", target.get("DB_NAME"))
        check("DB_TABLES 恰好是 myapp_items、myapp_orders（不含其他服务的表）", got == want_tables, sorted(got))
        check("DB_SEED=db/seed.sql，DB_MOCK_DIR=db/mock",
              target.get("DB_SEED") == "db/seed.sql" and str(target.get("DB_MOCK_DIR", "")).rstrip("/") == "db/mock",
              {k: target.get(k) for k in ("DB_SEED", "DB_MOCK_DIR")})
        check("跑了 probe_db.sh", "probe_db.sh" in allc, "")
        rc, _ = a(f"test -f {repo}/.agents/skills/myapp-ops/references/db.md && grep -q myapp_orders {repo}/.agents/skills/myapp-ops/SKILL.md")
        check("myapp-ops 已更新：有 references/db.md，SKILL.md 列出本服务的表", rc == 0, "")
        snap = os.path.join(HERE, "db-before.txt")
        if os.path.exists(snap):
            check("数据库没被改（所有表的 CHECKSUM 不变）", db_checksums() == open(snap).read(), "")

    if rid == "R10":  # /items 为空：查原因并导数据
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
