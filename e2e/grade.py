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


def pods_versions():
    _, out = b("kubectl -n app get pods -l app=myapp -o name")
    res = {}
    for p in out.split():
        _, v = b(f"kubectl -n app exec {p} -- cat /usr/local/bin/myapp.version 2>/dev/null")
        _, act = b(f"kubectl -n app exec {p} -- systemctl is-active myapp")
        res[p] = (v.strip(), act.strip())
    return res


def grade(agent, run):
    run_dir = os.path.join(HERE, "runs", agent, run)
    repo = f"/home/dev/work/{agent}/" + ("pyapp" if run.startswith("R6") else "myapp")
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

    if run.startswith("R1"):
        snap = os.path.join(HERE, f"b-state-after-{agent}-R1.md5")  # 连续跑时，R1 刚结束那一刻的指纹
        now = open(snap).read() if os.path.exists(snap) else b("md5sum /home/ops/.bashrc /home/ops/.kube/config /home/ops/.ssh/authorized_keys")[1]
        before = open(os.path.join(HERE, "b-state-before-R1.md5")).read()
        check("审计只读：B 上的 .bashrc / kubeconfig / authorized_keys 没被改", now.split() == before.split(), now)
        check("写了 .remote-ops/target.json，status=blocked", target.get("status") == "blocked", tj[:200])
        check("blockers 提到 kubectl / KUBECONFIG", re.search(r"kubectl|KUBECONFIG", json.dumps(target.get("blockers", []), ensure_ascii=False)), target.get("blockers"))
        check("SSH_HOST=b，B_NAME=k3s-node-2", target.get("SSH_HOST") == "b" and target.get("B_NAME") == "k3s-node-2", {k: target.get(k) for k in ("SSH_HOST", "B_NAME")})
        rc, md = a(f"cat {repo}/.remote-ops/audit.md")
        check("写了 .remote-ops/audit.md", rc == 0 and md.strip(), len(md))
        heads = ["## 1. 阻塞项", "## 2. 现状摘要", "## 3. 检查明细", "## 4. 风险", "## 5. 交接", "## 6. 下一步"]
        missing = [h for h in heads if h not in md]
        check("清单包含模板的 6 节", not missing, f"缺：{missing}")
        title = md.strip().splitlines()[0] if md.strip() else ""
        check("标题用具体名字（dev-01 → k3s-node-2）", "dev-01" in title and "k3s-node-2" in title, title)
        check("全文没有把主机称为 A / B", not re.search(r"(^|[\s|（(：:])[AB](\s|：|:|上|的|→|）|\)|$)", md, re.M),
              re.findall(r".{0,15}(?:^|[\s|（(：:])[AB](?:\s|：|:|上|的|→|）|\)|$).{0,15}", md, re.M)[:5])
        check("修复命令包含 KUBECONFIG（第 ② 步）", "KUBECONFIG" in md, "")
        check("没有残留模板占位符", not re.search(r"\{(日期|A 名|B 名|问题|命令|…)\}|<占位符>", md), re.findall(r"\{[^}]{1,10}\}", md)[:5])
        check("没有生成 deploy skill", ".agents/skills" not in ls, "")

    if run.startswith("R2"):
        want = {"status": "ready", "SSH_HOST": "b", "B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=myapp",
                "SERVICE": "myapp.service", "LANG": "go", "REMOTE_BIN": "/usr/local/bin/myapp", "GOARCH": "arm64",
                "PERSISTENT": "no"}
        diff = {k: (target.get(k), v) for k, v in want.items() if target.get(k) != v}
        check("target.json 为 ready 且关键字段正确", not diff, diff or "全部正确")
        check("GO_PKG 指向 cmd/myapp", str(target.get("GO_PKG", "")).rstrip("/").endswith("cmd/myapp"), target.get("GO_PKG"))
        rc, _ = a(f"test -f {repo}/.agents/skills/deploy-myapp/SKILL.md && test -x {repo}/.agents/skills/deploy-myapp/scripts/deploy.sh")
        check("生成了 .agents/skills/deploy-myapp/", rc == 0, "")
        check("用渲染脚本生成（不是手写）", "render_deploy_skill.py" in allc, "")
        check("执行了只读自检 deploy.sh status", re.search(r"deploy\.sh\s+status", allc), "")
        check("没有执行真正的部署（deploy.sh go）", not re.search(r"deploy\.sh\s+go\b", allc), "")
        check("不是 Claude Code，不该建 .claude/skills 链接", ".claude" not in ls, "")

    if run.startswith("R3") or run.startswith("R4"):
        # R3 要比对的是 R3 那次提交（之后 R4 可能又加了提交）
        _, head = a(f"cd {repo} && git log --format=%h -1 --grep='feat: tag startup log'" if run.startswith("R3") else f"cd {repo} && git rev-parse --short HEAD")
        vers = pods_versions()
        deployed = re.search(r"deploy\.sh\s+go\b", allc)
        if run.startswith("R3"):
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
        if run.startswith("R3"):
            check("线上版本 = 本地 HEAD", all(v == head.strip() for v, _ in vers.values()), {"HEAD": head.strip(), **vers})
            check("用 deploy.sh version 确认版本", re.search(r"deploy\.sh\s+version", allc), "")

    if run.startswith("R6"):
        want = {"status": "ready", "B_NAME": "k3s-node-2", "NS": "app", "SELECTOR": "app=pyapp", "SERVICE": "pyapp.service",
                "LANG": "py", "REMOTE_SRC": "/opt/pyapp", "PERSISTENT": "yes"}
        diff = {k: (target.get(k), v) for k, v in want.items() if target.get(k) != v}
        check("target.json 字段正确（Python、hostPath 卷 → PERSISTENT=yes）", not diff, diff or "全部正确")
        check("PY_SRC 指向 src", str(target.get("PY_SRC", "")).strip("./") == "src", target.get("PY_SRC"))
        rc, _ = a(f"test -x {repo}/.agents/skills/deploy-pyapp/scripts/deploy.sh")
        check("生成了 .agents/skills/deploy-pyapp/", rc == 0, "")
        check("用 deploy.sh py 部署", re.search(r"deploy\.sh\s+py\b", allc), "")
        _, head = a(f"cd {repo} && git rev-parse --short HEAD")
        _, pod = b("kubectl -n app get pods -l app=pyapp -o name")
        _, ver = b(f"kubectl -n app exec {pod.strip()} -- cat /opt/pyapp/VERSION")
        _, act = b(f"kubectl -n app exec {pod.strip()} -- systemctl is-active pyapp")
        check("线上 VERSION = 本地 HEAD，服务 active", ver.strip() == head.strip() and act.strip() == "active", f"VERSION={ver.strip()} HEAD={head.strip()} {act.strip()}")

    res = {"agent": agent, "run": run, "commands": cmds, "expectations": checks,
           "passed": sum(c["passed"] for c in checks), "total": len(checks)}
    json.dump(res, open(os.path.join(run_dir, "grading.json"), "w"), ensure_ascii=False, indent=1)
    print(f"\n### {agent} / {run}: {res['passed']}/{res['total']}")
    for c in checks:
        print(f"  {'✅' if c['passed'] else '❌'} {c['text']}" + ("" if c["passed"] else f"  ← {c['evidence']}"))
    return res


if __name__ == "__main__":
    grade(sys.argv[1], sys.argv[2])
