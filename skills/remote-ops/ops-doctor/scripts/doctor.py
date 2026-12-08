#!/usr/bin/env python3
"""只读诊断从本机编译并远程部署到 k3s 节点 Pod 内 systemd 服务的链路环境。

一次调用完成：本机与 repo 探查 → SSH 免密测试 → k3s 节点探查 → 目标 Pod 与服务探查 → MySQL 探查 → 基线规则判定。
不修改本机 repo、不写任何本地文件，也不修改远程 k3s 节点。

用法:
  python3 doctor.py --repo . [--host <SSH_HOST>] [选项...]
  python3 doctor.py --repo . --host b --json     # 输出纯 JSON，可直接管道给 render_ops_skill.py --from -
"""
import argparse
import datetime
import glob
import json
import os
import re
import shlex
import socket
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))

MIGRATION_TABLES = {
    "migrate_version", "alembic_version", "schema_migrations",
    "flyway_schema_history", "django_migrations", "goose_db_version",
    "ar_internal_metadata", "knex_migrations", "knex_migrations_lock",
    "typeorm_migrations", "prisma_migrations", "_prisma_migrations",
}

CONTROL_PERSIST_RE = re.compile(r"^(\d+)([smhd]?)$", re.I)


def run_cmd(cmd, cwd=None, stdin_text=None, timeout=30):
    try:
        r = subprocess.run(
            cmd,
            cwd=cwd,
            input=stdin_text,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except OSError as e:
        return 127, "", str(e)


def parse_sections(text):
    """解析 probe_*.sh 的 `## Section` + `key: value` 输出。"""
    sections = {}
    cur = "_root"
    sections[cur] = {"_lines": [], "_kv": {}}
    for raw in text.splitlines():
        line = raw.rstrip("\r")
        if line.startswith("## "):
            cur = line[3:].strip()
            sections.setdefault(cur, {"_lines": [], "_kv": {}})
            continue
        sections[cur]["_lines"].append(line)
        if ": " in line:
            k, _, v = line.partition(": ")
            k = k.strip()
            v = v.strip()
            if k in sections[cur]["_kv"]:
                prev = sections[cur]["_kv"][k]
                if isinstance(prev, list):
                    prev.append(v)
                else:
                    sections[cur]["_kv"][k] = [prev, v]
            else:
                sections[cur]["_kv"][k] = v
    return sections


def kv_get(sections, sec_prefix, key, default=""):
    for name, data in sections.items():
        if name == sec_prefix or name.startswith(sec_prefix):
            val = data["_kv"].get(key)
            if val is not None:
                return val[0] if isinstance(val, list) else val
    return default


def kv_all(sections, sec_prefix, key_prefix):
    out = {}
    for name, data in sections.items():
        if name == sec_prefix or name.startswith(sec_prefix):
            for k, v in data["_kv"].items():
                if k.startswith(key_prefix):
                    out[k] = v[0] if isinstance(v, list) else v
    return out


def read_existing_deploy_cfg(repo):
    """从 repo 已有 .agents/skills/*-ops/scripts/deploy.sh 读取上次配置（无需 target.json）。"""
    patterns = [
        os.path.join(repo, ".agents", "skills", "*-ops", "scripts", "deploy.sh"),
        os.path.join(repo, ".claude", "skills", "*-ops", "scripts", "deploy.sh"),
    ]
    found = []
    for pat in patterns:
        for p in sorted(glob.glob(pat)):
            rp = os.path.realpath(p)
            if rp not in [os.path.realpath(x) for x in found]:
                found.append(p)
    if not found:
        return None, {}
    path = found[0]
    cfg = {}
    in_block = False
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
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
                # 去掉行尾注释（在引号之外）
                val = raw_v
                # 处理 API_PORT=${API_PORT:-8080}
                m_def = re.match(r"^\$\{[A-Z0-9_]+:-([^}]*)\}", val)
                if m_def:
                    val = m_def.group(1)
                else:
                    try:
                        tokens = shlex.split(val, comments=True)
                        val = tokens[0] if tokens else ""
                    except ValueError:
                        val = val.split("#", 1)[0].strip().strip("'\"")
                if k == "LANG_KIND":
                    cfg["LANG"] = val
                elif k == "PY_UNPACK":
                    cfg["HAS_TAR"] = "yes" if val == "tar" else "no"
                else:
                    cfg[k] = val
    except OSError:
        return None, {}
    return os.path.relpath(path, repo), cfg


def parse_semver(s):
    m = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", s or "")
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0))


def arch_to_goarch(arch):
    a = (arch or "").strip().lower()
    if a in ("x86_64", "amd64"):
        return "amd64"
    if a in ("aarch64", "arm64"):
        return "arm64"
    return a


def ssh_base(host, ctrl_path):
    return [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=5",
        "-o", "ControlMaster=auto",
        "-o", f"ControlPath={ctrl_path}",
        "-o", "ControlPersist=60",
        host,
    ]


def parse_pods_table(lines):
    """解析 probe_remote.sh 的 Pods（不含 kube-system）输出。"""
    pods = []
    for line in lines:
        s = line.strip()
        if not s or s.startswith("kube_system_pods:") or s.startswith("No resources"):
            continue
        parts = s.split(None, 5)
        if len(parts) < 5:
            continue
        ns, name, phase, restarts, owner = parts[:5]
        labels_raw = parts[5] if len(parts) > 5 else ""
        labels = {}
        # k8s custom-columns .metadata.labels 输出 map[app:myapp pod-template-hash:xxx]
        m = re.match(r"^map\[(.*)\]$", labels_raw.strip())
        if m:
            for item in m.group(1).split():
                if ":" in item:
                    lk, _, lv = item.partition(":")
                    labels[lk] = lv
        else:
            for item in labels_raw.split(","):
                if "=" in item:
                    lk, _, lv = item.partition("=")
                    labels[lk.strip()] = lv.strip()
        pods.append({
            "ns": ns,
            "name": name,
            "phase": phase,
            "restarts": restarts,
            "owner": owner,
            "labels": labels,
        })
    return pods


def derive_selector(pod):
    """从 Pod labels 里挑出稳定的业务 selector（排除 pod-template-hash 等动态标签）。"""
    ignore = {"pod-template-hash", "controller-revision-hash", "statefulset.kubernetes.io/pod-name"}
    labels = {k: v for k, v in pod["labels"].items() if k not in ignore}
    for pref in ("app", "app.kubernetes.io/name", "service", "component", "name"):
        if pref in labels:
            return f"{pref}={labels[pref]}"
    if labels:
        k = sorted(labels)[0]
        return f"{k}={labels[k]}"
    return ""


def group_pods(pods):
    """按 (ns, selector) 对 Pod 分组，代表同一个工作负载。"""
    groups = {}
    for p in pods:
        if p["phase"] not in ("Running", "Pending", "CrashLoopBackOff"):
            continue
        sel = derive_selector(p)
        key = (p["ns"], sel or p["name"])
        groups.setdefault(key, []).append(p)
    out = []
    for (ns, sel), plist in sorted(groups.items()):
        out.append({
            "ns": ns,
            "selector": sel,
            "pods": plist,
            "pod": plist[0]["name"],
            "replicas": len(plist),
        })
    return out


def match_pod_group(groups, hints, explicit_pod="", prev_ns="", prev_sel=""):
    if explicit_pod:
        ns_want, pod_want = ("", explicit_pod)
        if "/" in explicit_pod:
            ns_want, pod_want = explicit_pod.split("/", 1)
        hits = [
            g for g in groups
            if (not ns_want or g["ns"] == ns_want)
            and any(pod_want in p["name"] or pod_want == g["selector"] for p in g["pods"])
        ]
        if len(hits) == 1:
            return hits[0], hits
        return None, hits

    if prev_ns and prev_sel:
        hits = [g for g in groups if g["ns"] == prev_ns and g["selector"] == prev_sel]
        if len(hits) == 1:
            return hits[0], hits

    scored = []
    clean_hints = {h.lower() for h in hints if h and len(h) >= 2}
    for g in groups:
        score = 0
        sel_val = g["selector"].split("=", 1)[-1].lower() if "=" in g["selector"] else ""
        pod_names = [p["name"].lower() for p in g["pods"]]
        for h in clean_hints:
            if sel_val == h:
                score = max(score, 100)
            elif any(p.startswith(h + "-") or p == h for p in pod_names):
                score = max(score, 80)
            elif h in sel_val or any(h in p for p in pod_names):
                score = max(score, 40)
        if score > 0:
            scored.append((score, g))
    if not scored:
        return None, groups
    scored.sort(key=lambda x: -x[0])
    top = scored[0][0]
    best = [g for s, g in scored if s == top]
    if len(best) == 1:
        return best[0], best
    return None, best


def parse_running_services(lines):
    svcs = []
    for line in lines:
        if " | ExecStart=" not in line:
            continue
        parts = [p.strip() for p in line.split("|")]
        name = parts[0]
        exec_start = parts[1].split("=", 1)[1] if len(parts) > 1 and "=" in parts[1] else ""
        user = parts[2].split("=", 1)[1] if len(parts) > 2 and "=" in parts[2] else ""
        svcs.append({"name": name, "exec_start": exec_start, "user": user})
    return svcs


def match_service(svcs, hints, explicit_svc="", prev_svc=""):
    if explicit_svc:
        want = explicit_svc if explicit_svc.endswith(".service") else explicit_svc + ".service"
        hits = [s for s in svcs if s["name"] == want or s["name"] == explicit_svc]
        return (hits[0], hits) if len(hits) == 1 else (None, hits or svcs)
    if prev_svc:
        hits = [s for s in svcs if s["name"] == prev_svc]
        if len(hits) == 1:
            return hits[0], hits
    if len(svcs) == 1:
        return svcs[0], svcs
    clean_hints = {h.lower() for h in hints if h and len(h) >= 2}
    scored = []
    for s in svcs:
        base = re.sub(r"\.service$", "", s["name"].lower())
        ex = s["exec_start"].lower()
        score = 0
        for h in clean_hints:
            if base == h:
                score = max(score, 100)
            elif base.startswith(h + "-") or base.endswith("-" + h):
                score = max(score, 70)
            elif h in base or h in ex:
                score = max(score, 40)
        if score > 0:
            scored.append((score, s))
    if not scored:
        return None, svcs
    scored.sort(key=lambda x: -x[0])
    top = scored[0][0]
    best = [s for sc, s in scored if sc == top]
    return (best[0], best) if len(best) == 1 else (None, best)


def detect_py_src(repo, entry_candidates, markers):
    """推导 Python 项目的源码目录（相对 repo）。"""
    for d in ("src", "app"):
        if os.path.isdir(os.path.join(repo, d)):
            if any(f.endswith(".py") for _, _, fs in os.walk(os.path.join(repo, d)) for f in fs):
                return d
    for c in entry_candidates.split():
        parent = os.path.dirname(c)
        if parent:
            return parent
    return "."


def detect_remote_src(exec_start, working_dir, mounts):
    """从 Python 服务的 ExecStart / WorkingDirectory / mount 推导容器内代码目录。"""
    if working_dir and working_dir != "/":
        return working_dir
    for tok in exec_start.split():
        if tok.startswith("/") and tok.endswith(".py"):
            return os.path.dirname(tok)
    for mpath in mounts:
        if mpath.startswith("/opt/") or "site-packages" in mpath:
            return mpath
    return ""


def detect_remote_bin(exec_start):
    for tok in exec_start.split():
        if tok.startswith("/"):
            return tok
    return ""


def find_mount_for_path(path, mounts):
    if not path:
        return ""
    if path in mounts:
        return mounts[path]
    # 找最长前缀匹配
    best_k, best_v = "", ""
    for k, v in mounts.items():
        if path == k or path.startswith(k.rstrip("/") + "/"):
            if len(k) > len(best_k):
                best_k, best_v = k, v
    return best_v


def is_persistent_mount(mount_str):
    if not mount_str:
        return "no"
    # 格式：`/ (overlay, overlay)` 或 `/opt/pyapp (ext4, /dev/...)`
    m = re.match(r"^(\S+)\s*\(([^,]+)", mount_str.strip())
    if not m:
        return "no"
    mp, fs = m.group(1), m.group(2).strip()
    if mp == "/" and fs == "overlay":
        return "no"
    return "yes"


def check_ssh_config_ok(host_cfg_str):
    """检查 ssh -G 输出是否已具备推荐选项（ControlPersist 10m 与 600 等价）。"""
    if not host_cfg_str or "没有这个 Host" in host_cfg_str:
        return False, "未在 ~/.ssh/config 中配置别名"
    kv = {}
    for tok in host_cfg_str.split():
        if "=" in tok:
            k, _, v = tok.partition("=")
            kv[k.lower()] = v.lower()
    missing = []
    if kv.get("batchmode") != "yes":
        missing.append("BatchMode yes")
    cm = kv.get("controlmaster", "no")
    if cm not in ("auto", "yes", "autoask"):
        missing.append("ControlMaster auto")
    cp = kv.get("controlpersist", "no")
    if cp in ("no", "0", ""):
        missing.append("ControlPersist 10m")
    return (len(missing) == 0), ("缺少 " + "、".join(missing) if missing else "ok")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", default=".", help="repo 目录路径")
    ap.add_argument("--host", default="", help="k3s 节点的 SSH 别名或 user@ip")
    ap.add_argument("--pod", default="", help="显式指定目标 Pod（<ns>/<pod> 或 <pod>）")
    ap.add_argument("--service", default="", help="显式指定目标 systemd 服务名")
    ap.add_argument("--container", default="", help="多容器 Pod 时指定容器名")
    ap.add_argument("--db", default="", help="显式指定 MySQL 库名")
    ap.add_argument("--db-via", default="", choices=("", "host", "pod"), help="MySQL 执行位置")
    ap.add_argument("--db-host", default="")
    ap.add_argument("--db-port", default="")
    ap.add_argument("--db-socket", default="")
    ap.add_argument("--db-user", default="")
    ap.add_argument("--db-pass-cmd", default="")
    ap.add_argument("--json", action="store_true", help="输出纯 JSON（可直接管道给 render_ops_skill.py --from -）")
    args = ap.parse_args()

    repo = os.path.abspath(args.repo)
    existing_deploy_path, prev = read_existing_deploy_cfg(repo)

    # 确定 SSH_HOST：优先用户显式传入；其次 repo 已有 *-ops/scripts/deploy.sh；绝不从 ~/.ssh/config 猜测
    ssh_host = args.host.strip() or prev.get("SSH_HOST", "").strip()

    # ---------- 0. 已知节点时先测 SSH：连不上立刻快速止损，不做任何其他检查 ----------
    ctrl_dir = None
    ctrl_path = ""
    if ssh_host:
        ctrl_dir = tempfile.mkdtemp(prefix="ro-doc-")
        ctrl_path = os.path.join(ctrl_dir, "cm-%C")
        rc_ssh, _, err_ssh = run_cmd(ssh_base(ssh_host, ctrl_path) + ["true"], timeout=10)
        if rc_ssh != 0:
            try:
                for fn in os.listdir(ctrl_dir):
                    os.unlink(os.path.join(ctrl_dir, fn))
                os.rmdir(ctrl_dir)
            except OSError:
                pass
            local_host = socket.gethostname().split(".")[0] or "localhost"
            err_line = (err_ssh or "连接失败").strip().splitlines()[0]
            if "permission denied" in err_line.lower():
                title = f"为 {local_host} → {ssh_host} 配置 SSH 密钥免密登录"
                fix = f"ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_{ssh_host} -N '' && ssh-copy-id -i ~/.ssh/id_ed25519_{ssh_host}.pub {ssh_host}"
            else:
                title = f"修复 {local_host} → {ssh_host} 的 SSH 连通性"
                fix = f"检查 {ssh_host} 的网络可达性、SSH 端口/防火墙、sshd 状态，以及 ~/.ssh/config 中的 HostName/Port/User"
            blocker = {
                "id": "阻塞 1",
                "title": title,
                "impact": f"无法通过 SSH 连接到 {ssh_host}，已跳过其余全部检查",
                "evidence": f"ssh -o BatchMode=yes -o ConnectTimeout=5 {ssh_host} true 报错：{err_line}",
                "fix": fix,
                "verify": f"ssh -o BatchMode=yes {ssh_host} hostname → 返回节点主机名",
            }
            payload = {
                "audited_at": datetime.date.today().isoformat(),
                "SSH_HOST": ssh_host,
                "B_NAME": ssh_host,
                "status": "blocked",
                "stop_reason": "ssh_unreachable",
                "blockers": [f"阻塞 1：{title}"],
                "risks": [],
                "local_hostname": local_host,
                "checks": {"SSH": {"status": "阻塞", "text": f"ssh {ssh_host} 连接失败：{err_line}"}},
                "blocker_details": [blocker],
                "risk_details": [],
                "suggestions": [],
                "facts": {},
            }
            if args.json:
                print(json.dumps(payload, ensure_ascii=False, indent=2))
            else:
                print(f"**阻塞** — {local_host} → {ssh_host}：SSH 连接失败（{err_line}），已停止后续所有检查。")
                print("\n## 需要处理")
                print(f"\n### 阻塞 1：{title}")
                print(f"- **影响**：{blocker['impact']}")
                print(f"- **依据**：{blocker['evidence']}")
                print(f"- **修复**：{blocker['fix']}")
                print(f"- **验证**：{blocker['verify']}")
            sys.exit(1)

    # ---------- 1. 本机与 repo 探查 ----------
    local_cmd = ["bash", os.path.join(HERE, "probe_local.sh")]
    if ssh_host:
        local_cmd.append(ssh_host)
    rc_l, out_l, err_l = run_cmd(local_cmd, cwd=repo, timeout=20)
    loc = parse_sections(out_l)

    local_host = kv_get(loc, "本机系统", "hostname", "localhost")
    local_os = kv_get(loc, "本机系统", "os", "")
    local_shell = os.path.basename(kv_get(loc, "本机系统", "login_shell", "bash"))
    ssh_hosts_list = kv_get(loc, "SSH", "hosts", "").split()

    # 判断 repo 语言
    has_go = "Repo: Go" in loc
    has_py = "Repo: Python" in loc
    lang = "go" if has_go else ("py" if has_py else prev.get("LANG", ""))

    go_module = kv_get(loc, "Repo: Go", "module", "")
    go_directive = kv_get(loc, "Repo: Go", "go_directive", "")
    go_toolchain = kv_get(loc, "Repo: Go", "toolchain", "")
    main_pkgs = kv_get(loc, "Repo: Go", "main_pkgs", "").split()
    cgo_files = int(kv_get(loc, "Repo: Go", "cgo_files", "0") or 0)
    cgo_deps = kv_get(loc, "Repo: Go", "cgo_deps", "")

    py_entries = kv_get(loc, "Repo: Python", "entry_candidates", "")
    py_markers = kv_get(loc, "Repo: Python", "markers", "")
    py_src = prev.get("PY_SRC") or (detect_py_src(repo, py_entries, py_markers) if lang == "py" else "")

    sql_files = kv_get(loc, "Repo: 数据库线索", "sql_files", "").split()
    db_dirs = kv_get(loc, "Repo: 数据库线索", "db_dirs", "").split()
    db_drivers = kv_get(loc, "Repo: 数据库线索", "db_drivers", "").split()
    repo_table_refs_raw = kv_get(loc, "Repo: 数据库线索", "repo_table_refs", "none")
    repo_table_refs = [] if repo_table_refs_raw in ("", "none") else repo_table_refs_raw.split()

    repo_units = kv_all(loc, "Repo: 部署相关文件", "unit[")
    deploy_scripts = kv_get(loc, "Repo: 部署相关文件", "deploy_scripts", "")
    agent_docs = kv_all(loc, "Repo: 部署相关文件", "agent_doc[")

    # 收集匹配线索
    repo_name = os.path.basename(repo)
    hints = [repo_name]
    if go_module:
        hints.append(go_module.rstrip("/").split("/")[-1])
    for mp in main_pkgs:
        b = os.path.basename(mp.rstrip("/"))
        if b and b != ".":
            hints.append(b)
    for uk in repo_units:
        m = re.search(r"unit\[(.+)\]", uk)
        if m:
            hints.append(re.sub(r"\.service$", "", os.path.basename(m.group(1))))

    # 结果容器
    blockers = []    # {"id": "阻塞 1", "title": ..., "impact": ..., "evidence": ..., "fix": ..., "verify": ...}
    risks = []       # {"id": "风险 1", ...}
    suggestions = [] # {"id": "建议 1", "title": ..., "detail": ...}
    checks = {}      # scope -> {"status": "正常|需留意|阻塞|未探查|不涉及", "text": ...}
    facts = {}

    def add_blocker(title, impact, evidence, fix, verify):
        blockers.append({
            "id": f"阻塞 {len(blockers) + 1}",
            "title": title, "impact": impact, "evidence": evidence, "fix": fix, "verify": verify,
        })

    def add_risk(title, impact, evidence, fix, verify):
        risks.append({
            "id": f"风险 {len(risks) + 1}",
            "title": title, "impact": impact, "evidence": evidence, "fix": fix, "verify": verify,
        })

    def add_suggestion(title, detail):
        suggestions.append({"id": f"建议 {len(suggestions) + 1}", "title": title, "detail": detail})

    # 若未指定 SSH_HOST 且 repo 没有已有 *-ops，立刻返回 need_host，绝不猜测
    if not ssh_host:
        res = {
            "status": "need_host",
            "local_hostname": local_host,
            "repo_lang": lang,
            "ssh_hosts": ssh_hosts_list,
            "message": f"需要用户指定 k3s 节点的 SSH 连接方式（~/.ssh/config 现有：{', '.join(ssh_hosts_list) or '无'}）",
        }
        if args.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(f"NEED_HOST: 未指定 k3s 节点（本机：{local_host}，repo 语言：{lang or '未识别'}）")
            print(f"~/.ssh/config 现有别名：{', '.join(ssh_hosts_list) if ssh_hosts_list else '无'}")
            print("请向用户询问 k3s 节点的 SSH 别名（或 IP 与登录用户），切勿自行猜测。")
        sys.exit(2)

    # ---------- 检查本机工具与配置 ----------
    req_tools = ["ssh", "bash", "git", "python3"]
    if lang == "go":
        req_tools.append("go")
    elif lang == "py":
        req_tools.append("tar")
    missing_req = [t for t in req_tools if kv_get(loc, "本机工具", t, "MISSING") == "MISSING"]
    if missing_req:
        add_blocker(
            f"在 {local_host} 安装必需工具：{'、'.join(missing_req)}",
            "缺少生成或部署脚本依赖的本机工具，部署链路无法运行",
            f"{local_host} 缺少 {', '.join(missing_req)}",
            f"sudo apt install -y {' '.join('openssh-client' if t == 'ssh' else t for t in missing_req if t != 'go')}"
            + ("（Go 请从 go.dev/dl 安装到 /usr/local/go）" if "go" in missing_req else ""),
            " && ".join(f"command -v {t}" for t in missing_req) + " → 均返回路径",
        )

    if local_os and not any(x in local_os.lower() for x in ("linux", "ubuntu", "debian", "centos", "alpine", "fedora", "rhel", "rocky", "arch")):
        add_suggestion(f"{local_host} 非 Linux 环境", f"当前系统为 {local_os}，本插件仅完整适配 Linux（可在 WSL2/Linux 虚拟机运行）。")

    # Go 版本与 CGO 检查
    local_go_str = kv_get(loc, "本机工具", "go", "MISSING")
    if lang == "go" and local_go_str != "MISSING":
        need_ver_str = go_toolchain or go_directive
        cur_v, need_v = parse_semver(local_go_str), parse_semver(need_ver_str)
        if cur_v and need_v and cur_v < need_v:
            add_risk(
                f"升级 {local_host} 的 Go 到 {need_ver_str} 及以上",
                "本机 Go 低于 go.mod 要求，编译可能失败或触发自动下载工具链",
                f"本机 {local_go_str}，go.mod 要求 {need_ver_str}",
                f"从 go.dev/dl 安装 Go {need_ver_str} 到 /usr/local/go",
                "go version → 版本不低于 " + need_ver_str,
            )
        if cgo_files > 0 or cgo_deps:
            add_risk(
                "确认 CGO 编译环境与容器 libc 一致",
                "含 CGO 代码，无法用 CGO_ENABLED=0 静态交叉编译",
                f"cgo_files={cgo_files} cgo_deps={cgo_deps or '无'}",
                "在与容器同架构/同 libc 环境下编译，或在 deploy.sh 中调整 CGO_ENABLED",
                "ldd <产物> → 无缺失动态库",
            )

    # 非交互 shell 环境变量检查（probe_local.sh 输出 `KEY=VAL` 格式）
    fresh_env = {}
    for sec_name, sec_data in loc.items():
        if sec_name.startswith("从零启动的非交互"):
            for l in sec_data["_lines"]:
                if "=" in l:
                    ek, _, ev = l.partition("=")
                    fresh_env[ek.strip()] = ev.strip()
    fresh_pager = fresh_env.get("PAGER", "")
    fresh_git_pager = fresh_env.get("GIT_PAGER", "")
    fresh_go = fresh_env.get("go", "")
    rc_target = "~/.zshenv" if local_shell == "zsh" else "~/.bashrc（顶部非交互判断之前）"
    missing_env = []
    if fresh_pager != "cat" or fresh_git_pager != "cat":
        missing_env.append("export PAGER=cat GIT_PAGER=cat SYSTEMD_PAGER=")
    if lang == "go" and fresh_go == "MISSING" and local_go_str != "MISSING":
        missing_env.append('export PATH="/usr/local/go/bin:$HOME/go/bin:$PATH"')
    if missing_env:
        add_suggestion(
            f"在 {local_host} 的 {rc_target} 导出非交互环境变量",
            f"新开非交互 Agent 会话读不到交互 shell 配置。写入：`{'; '.join(missing_env)}`。",
        )

    # 提效工具（按 repo 语言筛选，Py2 在探查容器后决定）
    if kv_get(loc, "本机工具", "rg", "MISSING") == "MISSING":
        add_suggestion("安装 ripgrep (rg)", "加速 Agent 代码检索。`sudo apt install -y ripgrep`。")
    if lang == "go" and kv_get(loc, "本机工具", "golangci-lint", "MISSING") == "MISSING":
        add_suggestion("安装 golangci-lint", "本地检查比 go vet 多拦一层静态问题。`curl -sSfL https://raw.githubusercontent.com/golangci/golangci-lint/HEAD/install.sh | sh -s -- -b \"$(go env GOPATH)/bin\"`。")

    # Repo 冲突风险（排除本工具自己生成的 .agents/skills/*-ops/scripts/deploy.sh）
    other_deploy_scripts = [
        p for p in deploy_scripts.split()
        if not re.match(r"^\.(agents|claude|cursor)/skills/[^/]+-ops/scripts/deploy\.sh$", p)
    ]
    if other_deploy_scripts:
        add_risk(
            "核对 repo 已有部署脚本与新 skill 的分工",
            "repo 已有部署脚本，可能与新生成的运维 skill 重叠或口径不一致",
            f"发现 {', '.join(other_deploy_scripts)}",
            "由你决定保留或停用旧脚本，生成的新 skill 不会修改它",
            "确认团队统一使用同一部署入口",
        )
    for dk, dv in agent_docs.items():
        m = re.search(r"deploy_mentions=(\d+)", dv)
        if m and int(m.group(1)) > 0:
            doc_name = re.sub(r"^agent_doc\[|\]$", "", dk)
            add_risk(
                f"检查 {doc_name} 中的部署说明是否与运维 skill 冲突",
                f"{doc_name} 包含部署指令，可能与生成的运维 skill 冲突",
                f"{doc_name} 命中 {m.group(1)} 处部署相关关键词",
                f"按需清理 {doc_name} 里的旧部署步骤（本工具不会自动修改它）",
                f"确认 {doc_name} 无矛盾部署指令",
            )

    # 本机关键工具版本摘要
    tool_versions = []
    for t in ("ssh", "bash", "git", "python3", "go", "tar"):
        if t == "go" and lang != "go":
            continue
        if t == "tar" and lang != "py":
            continue
        tv = kv_get(loc, "本机工具", t, "MISSING")
        if tv != "MISSING":
            ver_m = re.search(r"(\d+\.\d+(?:\.\d+|p\d+)?)", tv.split("|", 1)[-1])
            tool_versions.append(f"{t} {ver_m.group(1)}" if ver_m else t)
    checks["本机"] = {
        "status": "阻塞" if missing_req else "正常",
        "text": f"{local_host}：缺少 {', '.join(missing_req)}" if missing_req else f"{local_host}：{' · '.join(tool_versions)}",
    }

    # ---------- 2. SSH 配置核对与远程探查（SSH 连通性已在第 0 步验证并复用 ControlMaster） ----------
    def cleanup_ctrl():
        if not ctrl_dir:
            return
        subprocess.run(["ssh", "-O", "exit", "-o", f"ControlPath={ctrl_path}", ssh_host],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for fn in os.listdir(ctrl_dir):
                os.unlink(os.path.join(ctrl_dir, fn))
            os.rmdir(ctrl_dir)
        except OSError:
            pass

    target = {
        "audited_at": datetime.date.today().isoformat(),
        "SSH_HOST": ssh_host,
        "B_NAME": ssh_host,
        "LANG": lang,
        "GO_PKG": ("./" + main_pkgs[0].lstrip("./")) if (lang == "go" and main_pkgs) else prev.get("GO_PKG", ""),
        "PY_SRC": py_src,
    }

    try:
        ssh_cfg_str = kv_get(loc, "SSH", f"host[{ssh_host}]", "")
        ssh_cfg_ok, ssh_cfg_msg = check_ssh_config_ok(ssh_cfg_str)
        if not ssh_cfg_ok:
            add_suggestion(f"完善 ~/.ssh/config 中 {ssh_host} 的配置", f"{ssh_cfg_msg}，建议补齐 BatchMode yes、ControlMaster auto、ControlPersist 10m。")

        # ---------- 3. 探查 k3s 节点 ----------
        with open(os.path.join(HERE, "probe_remote.sh"), encoding="utf-8") as f:
            probe_remote_src = f.read()
        rc_r, out_r, err_r = run_cmd(ssh_base(ssh_host, ctrl_path) + ["bash -s"], stdin_text=probe_remote_src, timeout=25)
        rem = parse_sections(out_r)

        b_name = kv_get(rem, "远程节点系统", "hostname", ssh_host)
        b_ip = kv_get(rem, "远程节点系统", "ip", "")
        b_arch = kv_get(rem, "远程节点系统", "arch", "")
        b_user = kv_get(rem, "远程节点系统", "user", "")
        b_shell = os.path.basename(kv_get(rem, "远程节点系统", "login_shell", "bash"))
        k3s_ver = kv_get(rem, "远程节点 Kubernetes", "k3s", "")
        if not k3s_ver or k3s_ver == "MISSING":
            k3s_ver = kv_get(rem, "远程节点 Kubernetes", "server_version", "")
        kctl_path = kv_get(rem, "远程节点 Kubernetes", "kubectl_path", "")
        user_kc = kv_get(rem, "远程节点 Kubernetes", "user_kubeconfig", "MISSING")
        kc_env = kv_get(rem, "远程节点 Kubernetes", "KUBECONFIG_env", "<unset>")
        kctl_acc = kv_get(rem, "远程节点 Kubernetes", "kubectl_access", "FAILED")

        target["B_NAME"] = b_name
        target["B_ARCH"] = b_arch
        target["K3S_VERSION"] = k3s_ver
        facts["node"] = f"{b_name}（ssh 别名 {ssh_host}" + (f"，{b_ip}" if b_ip else "") + f"，{b_arch}）"

        checks["SSH"] = {
            "status": "正常" if ssh_cfg_ok else "需留意",
            "text": f"ssh {ssh_host} → {b_name}" + (f"（{b_ip}）" if b_ip else "") + "，密钥免密",
        }

        if kctl_acc != "ok (no sudo)":
            is_k3s_symlink = "k3s" in kctl_path
            rc_file = "~/.zshenv" if b_shell == "zsh" else "~/.bashrc"
            if user_kc != "MISSING" and kc_env == "<unset>" and is_k3s_symlink:
                fix_cmd = (
                    f"ssh {ssh_host} 'grep -q KUBECONFIG {rc_file} || "
                    + (f"echo \"export KUBECONFIG=\\$HOME/.kube/config  # remote-ops\" >> {rc_file}'"
                       if b_shell == "zsh"
                       else f"sed -i \"1i export KUBECONFIG=\\$HOME/.kube/config  # remote-ops\" {rc_file}'")
                )
                add_blocker(
                    f"在 {b_name} 的 {rc_file} 第 1 行导出 KUBECONFIG",
                    f"{b_user} 用户不能免 sudo 执行 kubectl，所有远程探查与部署不可用",
                    f"~/.kube/config 已就绪（{user_kc}），但 KUBECONFIG 未设置，且 kubectl 指向 k3s（{kctl_path}）默认只读 root 专用的 k3s.yaml；非交互 ssh 的 bash 会读取 ~/.bashrc（但顶部交互判断会提前 return），因此写在第 1 行即生效",
                    fix_cmd,
                    f"ssh {ssh_host} 'kubectl get nodes' → 无需 sudo 列出 {b_name} Ready",
                )
            else:
                step1 = (
                    f"ssh -t {ssh_host} 'sudo mkdir -p /home/{b_user}/.kube && "
                    f"sudo cp /etc/rancher/k3s/k3s.yaml /home/{b_user}/.kube/config && "
                    f"sudo chown -R {b_user}: /home/{b_user}/.kube && chmod 600 /home/{b_user}/.kube/config'"
                )
                step2 = (
                    f" && ssh {ssh_host} 'grep -q KUBECONFIG {rc_file} || "
                    + (f"echo \"export KUBECONFIG=\\$HOME/.kube/config  # remote-ops\" >> {rc_file}'"
                       if b_shell == "zsh"
                       else f"sed -i \"1i export KUBECONFIG=\\$HOME/.kube/config  # remote-ops\" {rc_file}'")
                ) if is_k3s_symlink else ""
                add_blocker(
                    f"为 {b_name} 的 {b_user} 用户配置免 sudo 执行 kubectl",
                    f"当前 kubectl 状态为 {kctl_acc}，所有远程探查与部署不可用",
                    f"kubectl_access={kctl_acc}，user_kubeconfig={user_kc}，KUBECONFIG={kc_env}",
                    step1 + step2,
                    f"ssh {ssh_host} 'kubectl get nodes' → 无需 sudo 列出 {b_name} Ready",
                )
            checks["k3s"] = {"status": "阻塞", "text": f"{b_name} 上 kubectl 不可免 sudo 执行（见阻塞 {len(blockers)}）"}
            checks["目标 Pod 与服务"] = {"status": "未探查", "text": "kubectl 不可用"}
            checks["数据库"] = {"status": "未探查", "text": "kubectl 不可用"}
            return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)

        checks["k3s"] = {"status": "正常", "text": f"{b_name} · kubectl 免 sudo（{k3s_ver or 'k3s'}）"}

        # ---------- 4. 匹配并探查目标 Pod 与服务 ----------
        pod_lines = []
        for k, v in rem.items():
            if k.startswith("Pods"):
                pod_lines = v["_lines"]
                break
        pods = parse_pods_table(pod_lines)
        groups = group_pods(pods)
        grp, cand_groups = match_pod_group(
            groups, hints,
            explicit_pod=args.pod,
            prev_ns=prev.get("NS", ""),
            prev_sel=prev.get("SELECTOR", ""),
        )
        if not grp:
            cand_str = [f"{g['ns']}/{g['pod']}（selector={g['selector']}，{g['replicas']} 副本）" for g in cand_groups]
            if not cand_groups:
                add_blocker(
                    f"确认 {b_name} 上运行的目标 Pod",
                    "集群中未找到可匹配的业务 Pod",
                    "非 kube-system 业务 Pod 列表为空",
                    f"在 {b_name} 检查业务 Deployment 是否已就绪：`ssh {ssh_host} 'kubectl get pods -A'`",
                    f"ssh {ssh_host} 'kubectl get pods -A' → 出现业务 Pod",
                )
                checks["目标 Pod 与服务"] = {"status": "阻塞", "text": f"未找到业务 Pod（见阻塞 {len(blockers)}）"}
                return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)
            res = {
                "status": "need_choice",
                "choice_type": "pod",
                "local_hostname": local_host,
                "B_NAME": b_name,
                "candidates": cand_str,
                "message": "匹配到多个或无法自动唯一确定的 Pod，请让用户选择后传 --pod <ns>/<pod> 重跑",
            }
            if args.json:
                print(json.dumps(res, ensure_ascii=False, indent=2))
            else:
                print(f"NEED_CHOICE(pod): 在 {b_name}（ssh 别名 {ssh_host}）上无法唯一匹配目标 Pod，候选：")
                for c in cand_str:
                    print(f"  - {c}")
                print("请询问用户确认后，传 --pod <ns>/<pod> 重新执行。")
            sys.exit(2)

        ns, pod_name, selector = grp["ns"], grp["pod"], grp["selector"]
        replicas = grp["replicas"]
        ctr = args.container or prev.get("CONTAINER", "")

        with open(os.path.join(HERE, "probe_pod.sh"), encoding="utf-8") as f:
            probe_pod_src = f.read()

        def run_probe_pod(svc_arg=""):
            p_args = [ns, pod_name]
            if svc_arg or ctr:
                p_args.append(svc_arg)
            if ctr:
                p_args.append(ctr)
            remote_cmd = "bash -s -- " + " ".join(shlex.quote(x) for x in p_args)
            _, out_p, _ = run_cmd(ssh_base(ssh_host, ctrl_path) + [remote_cmd], stdin_text=probe_pod_src, timeout=25)
            return parse_sections(out_p), out_p

        pod1, _ = run_probe_pod("")
        pid1 = kv_get(pod1, "容器内部", "pid1", "")
        ctr_arch = kv_get(pod1, "容器内部", "arch", b_arch)
        ctr_count = int(kv_get(pod1, "Pod 元信息", "container_count", "1") or 1)
        has_sh = kv_get(pod1, "容器内部", "tool[sh]", "MISSING") != "MISSING"
        has_tar = kv_get(pod1, "容器内部", "tool[tar]", "MISSING") != "MISSING"
        ctr_py3 = kv_get(pod1, "容器内部", "python3_version", "")
        ctr_py = kv_get(pod1, "容器内部", "python_version", "")

        if ctr_count > 1 and not ctr:
            # 从 Pod 元信息提取所有容器名
            ctrs = [v.split()[0] for l in pod1.get("Pod 元信息", {}).get("_lines", [])
                    if l.startswith("container: ") for v in [l[len("container: "):].strip()]]
            if ctrs:
                ctr = ctrs[0]

        target.update({
            "NS": ns,
            "SELECTOR": selector,
            "CONTAINER": ctr if ctr_count > 1 else "",
            "GOARCH": arch_to_goarch(ctr_arch),
            "HAS_TAR": "yes" if has_tar else "no",
        })

        if pid1 != "systemd":
            add_blocker(
                f"{ns}/{pod_name} 容器 PID 1 不是 systemd（当前为 {pid1 or '未知'}）",
                "容器内 systemctl 部署方案不适用：重启服务会导致容器重建并丢失可写层改动",
                f"容器 /proc/1/comm 为 {pid1 or '空'}",
                "改用代码挂载 hostPath/PVC 卷配合 kubectl rollout restart，或直接重建镜像发布",
                "确认采用上述替代方案",
            )
            checks["目标 Pod 与服务"] = {"status": "阻塞", "text": f"{ns}/{pod_name} PID 1={pid1}（见阻塞 {len(blockers)}）"}
            return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)

        if not has_sh:
            add_blocker(
                f"{ns}/{pod_name} 容器内缺少 sh",
                "所有 kubectl exec ... sh -c 命令不可用",
                "容器内未找到 sh",
                "需在镜像中提供 /bin/sh 或调整部署方案",
                f"ssh {ssh_host} 'kubectl -n {ns} exec {pod_name} -- sh -c true'",
            )
            checks["目标 Pod 与服务"] = {"status": "阻塞", "text": f"{ns}/{pod_name} 缺少 sh（见阻塞 {len(blockers)}）"}
            return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)

        # 匹配目标 systemd 服务
        svcs = parse_running_services(pod1.get("运行中的非系统服务", {}).get("_lines", []))
        svc_obj, cand_svcs = match_service(
            svcs, hints,
            explicit_svc=args.service,
            prev_svc=prev.get("SERVICE", ""),
        )
        if not svc_obj:
            cand_str = [f"{s['name']}（ExecStart={s['exec_start']}）" for s in cand_svcs]
            if not cand_svcs:
                add_blocker(
                    f"在 {ns}/{pod_name} 中未找到运行中的业务 systemd 服务",
                    "无法确定要重启和替换的目标服务",
                    "systemctl list-units 未发现运行中的非系统服务",
                    f"检查容器内服务状态：`ssh {ssh_host} 'kubectl -n {ns} exec {pod_name} -- systemctl list-units --type=service'`",
                    "目标服务处于 active (running)",
                )
                checks["目标 Pod 与服务"] = {"status": "阻塞", "text": f"无运行中业务服务（见阻塞 {len(blockers)}）"}
                return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)
            res = {
                "status": "need_choice",
                "choice_type": "service",
                "local_hostname": local_host,
                "B_NAME": b_name,
                "pod": f"{ns}/{pod_name}",
                "candidates": cand_str,
                "message": "容器内有多个候选服务，请让用户选择后传 --service <服务名> 重跑",
            }
            if args.json:
                print(json.dumps(res, ensure_ascii=False, indent=2))
            else:
                print(f"NEED_CHOICE(service): 在 {ns}/{pod_name} 内发现多个候选服务：")
                for c in cand_str:
                    print(f"  - {c}")
                print("请询问用户确认后，传 --service <服务名> 重新执行。")
            sys.exit(2)

        svc_name = svc_obj["name"]
        pod2, raw_pod2 = run_probe_pod(svc_name)

        # 解析服务状态、unit、挂载、端口
        svc_state_lines = []
        svc_unit_lines = []
        svc_mounts = {}
        svc_ports = ""
        for k, v in pod2.items():
            if k.startswith(f"服务 {svc_name}：状态"):
                svc_state_lines = v["_lines"]
                svc_ports = v["_kv"].get("service_listen_ports", "")
                if isinstance(svc_ports, list):
                    svc_ports = svc_ports[0]
            elif k.startswith(f"服务 {svc_name}：unit"):
                svc_unit_lines = v["_lines"]
            elif k.startswith(f"服务 {svc_name}：涉及的路径"):
                for mk, mv in v["_kv"].items():
                    if mk.startswith("mount["):
                        p = mk[len("mount["):-1]
                        svc_mounts[p] = mv[0] if isinstance(mv, list) else mv

        state_kv = {}
        for l in svc_state_lines:
            if "=" in l and not l.startswith("service_listen_ports"):
                k, _, v = l.partition("=")
                state_kv[k.strip()] = v.strip()
        active_state = state_kv.get("ActiveState", "")
        svc_user = state_kv.get("User", "")
        working_dir = state_kv.get("WorkingDirectory", "")

        if active_state != "active":
            add_blocker(
                f"恢复 {ns}/{pod_name} 中的 {svc_name} 为 active 状态",
                f"当前服务状态为 {active_state or '未知'}，需先确认服务正常",
                f"ActiveState={active_state}",
                f"ssh {ssh_host} 'kubectl -n {ns} exec {pod_name} -- journalctl -u {svc_name} -n 50 --no-pager'",
                f"systemctl is-active {svc_name} → active",
            )

        # 确定部署路径与持久性
        exec_start = svc_obj["exec_start"]
        if lang == "go":
            remote_bin = detect_remote_bin(exec_start)
            target["REMOTE_BIN"] = remote_bin
            deploy_path = remote_bin
        else:
            remote_src = detect_remote_src(exec_start, working_dir, svc_mounts)
            target["REMOTE_SRC"] = remote_src
            deploy_path = remote_src

        mount_info = find_mount_for_path(deploy_path, svc_mounts)
        persistent = is_persistent_mount(mount_info)
        target["SERVICE"] = svc_name
        target["PERSISTENT"] = persistent

        # 伴随服务检测（共用同一代码目录或二进制）
        peers = []
        if deploy_path:
            for s in svcs:
                if s["name"] != svc_name and deploy_path in s["exec_start"]:
                    peers.append(s["name"])
        target["SERVICE_PEERS"] = peers
        if peers:
            add_risk(
                f"部署后联动重启伴随服务 {'、'.join(peers)}",
                f"{'、'.join(peers)} 与 {svc_name} 共用 {deploy_path}，只重启主服务会导致新旧代码并存",
                f"容器内运行服务 {', '.join(peers)} 的 ExecStart 也引用了 {deploy_path}",
                "已写入 SERVICE_PEERS，生成的 deploy.sh 会在主服务重启存活后自动联动重启",
                f"部署后检查 `systemctl show {peers[0]} -p ActiveEnterTimestamp` 晚于本次部署时间",
            )

        # API_PORT
        ports_list = [p for p in (svc_ports or "").split() if p.isdigit()]
        if len(ports_list) == 1:
            target["API_PORT"] = ports_list[0]
        elif prev.get("API_PORT") in ports_list:
            target["API_PORT"] = prev["API_PORT"]
        elif ports_list:
            target["API_PORT"] = ports_list[0]
        else:
            target["API_PORT"] = prev.get("API_PORT", "")

        # Python 2 / Python 版本一致性检查
        if lang == "py":
            is_ctr_py2 = bool(
                ("python2" in exec_start.lower())
                or (not ctr_py3 and ctr_py.startswith("Python 2."))
                or ("python2.7" in (remote_src or ""))
            )
            local_py2 = kv_get(loc, "本机工具", "python2", "")
            local_py3 = kv_get(loc, "本机工具", "python3", "")
            if is_ctr_py2:
                if local_py2:
                    target["PY_BIN"] = local_py2.split("|", 1)[0].strip()
                else:
                    add_suggestion(f"在 {local_host} 准备 Python 2.7 环境做本地检查", f"容器运行 Python 2（{ctr_py or '2.7'}），用本机 Python 3 做语法检查会误报。安装 python2.7 或用 pyenv/uv 建隔离环境。")
            else:
                if kv_get(loc, "本机工具", "ruff", "MISSING") == "MISSING" and not kv_get(loc, "本机工具", "venv_ruff", ""):
                    add_suggestion("安装 ruff", "本地检查可捕获未定义变量与错误导入。`uv tool install ruff` 或 `pip install ruff`。")
                ctr_v = parse_semver(ctr_py3)
                loc_v = parse_semver(local_py3)
                if ctr_v and loc_v and ctr_v[:2] != loc_v[:2]:
                    add_suggestion(
                        f"在 {local_host} 建 Python {ctr_v[0]}.{ctr_v[1]} 的 .venv",
                        f"容器是 Python {ctr_v[0]}.{ctr_v[1]}，本机是 {loc_v[0]}.{loc_v[1]}，本地检查结果可能不完全一致。`uv venv --python {ctr_v[0]}.{ctr_v[1]}`。",
                    )

        # Unit 风险检查（非 root User / repo unit 差异 / ExecStartPre|Post 外部同步）
        if svc_user and svc_user != "root":
            add_risk(
                f"核对 {deploy_path} 的文件属主与权限（User={svc_user}）",
                f"服务以非 root 用户 {svc_user} 运行，替换产物若权限不足会启动失败",
                f"{svc_name} 的 User={svc_user}",
                f"确保替换后 {deploy_path} 对 {svc_user} 可读可执行",
                f"D exec ls -la {deploy_path}",
            )
        for uk, uv in repo_units.items():
            m_ex = re.search(r"ExecStart=([^\s]+)", uv)
            if m_ex and deploy_path and m_ex.group(1) not in exec_start:
                ufile = re.sub(r"^unit\[|\]$", "", uk)
                add_risk(
                    f"核对 repo 的 {ufile} 与容器内 unit 的 ExecStart 差异",
                    "按 repo 理解的启动命令或路径与线上实际运行不一致",
                    f"{ufile} 写的是 {m_ex.group(1)}，容器内实际是 {exec_start}",
                    "以容器内实际路径为准（已按容器实际路径生成配置），按需同步更新 repo 里的 unit 文件",
                    "D unit 核对 ExecStart",
                )
        unit_text = "\n".join(svc_unit_lines)
        for hook in ("ExecStartPre=", "ExecStartPost="):
            for l in svc_unit_lines:
                if l.strip().startswith(hook) and re.search(r"sync|apisix|gateway|nginx|route|consul|etcd", l, re.I):
                    add_risk(
                        f"注意 {svc_name} 的 {hook[:-1]} 外部同步副作用",
                        "清空关联表或异常重启时，启动钩子可能把空配置同步到外部网关/注册中心",
                        l.strip(),
                        "种子数据补齐前不要执行 db-reset；误清后先 `D db-restore before-reset` 再 `D restart`",
                        "重启后检查外部路由/注册状态正常",
                    )

        pod_status = "正常" if not any(b for b in blockers if svc_name in b["title"]) else "阻塞"
        if pod_status == "正常" and peers:
            pod_status = "需留意"
        checks["目标 Pod 与服务"] = {
            "status": pod_status,
            "text": f"{ns}/{pod_name}（{replicas} 副本，PID 1 = systemd）→ {svc_name} active"
            + (f" · 伴随 {', '.join(peers)}" if peers else ""),
        }
        facts["target"] = (
            f"{b_name}（ssh `{ssh_host}`）· `{ns}` / `{selector}`（{replicas} 副本）· `{svc_name}` → `{deploy_path}`"
            + ("（持久卷）" if persistent == "yes" else "（容器可写层，Pod 重建后回到镜像版本）")
        )

        # ---------- 4b. 数据库探查 ----------
        has_db_clues = bool(args.db or args.db_via or sql_files or db_drivers or repo_table_refs or prev.get("DB_NAME"))
        if not has_db_clues:
            target["DB_TABLES"] = []
            checks["数据库"] = {"status": "不涉及", "text": "项目无数据库线索"}
        else:
            host_db_ok = kv_get(rem, "数据库", "db_login", "").startswith("ok")
            ctr_db_ok = kv_get(pod1, "容器内部", "container_db_login", "").startswith("ok")
            db_via = args.db_via or prev.get("DB_VIA") or ("host" if host_db_ok else ("pod" if ctr_db_ok else ""))
            db_host = args.db_host or prev.get("DB_HOST", "")
            db_port = args.db_port or prev.get("DB_PORT", "")
            db_socket = args.db_socket or prev.get("DB_SOCKET", "")
            db_user = args.db_user or prev.get("DB_USER", "")
            db_pass_cmd = args.db_pass_cmd or prev.get("DB_PASS_CMD", "")

            if not db_via and not (db_user or db_pass_cmd or db_host or db_socket):
                # 宿主机与容器默认均未免密登录，需要 Agent 只读排查容器配置/凭据工具
                target["DB_TABLES"] = [t for t in repo_table_refs if t.lower() not in MIGRATION_TABLES]
                target["DB_TABLES_VERIFIED"] = "no"
                facts["db_needs_container_inspect"] = True
                facts["container_my_cnf"] = kv_get(pod1, "容器内部", "container_my_cnf", "")
                facts["container_mysql_hosts"] = kv_get(pod1, "容器内部", "container_mysql_hosts", "")
                checks["数据库"] = {"status": "需留意", "text": "宿主机与容器默认免密均不可用，需检查容器内配置/凭据工具"}
                add_suggestion(
                    "确认数据库访问方式后重跑诊断",
                    "宿主机与容器默认登录均失败，已暂按代码线索推断表名（未经库内实查）。请读取容器内服务配置或凭据工具后，用 `--db-via pod --db-host ... --db-user ... --db-pass-cmd ...` 重跑。",
                )
            else:
                if not db_via:
                    db_via = "pod"
                with open(os.path.join(HERE, "probe_db.sh"), encoding="utf-8") as f:
                    probe_db_src = f.read()

                def run_probe_db(dbname=""):
                    env_prefix = []
                    for ek, ev in (("DB_HOST", db_host), ("DB_PORT", db_port), ("DB_SOCKET", db_socket),
                                   ("DB_USER", db_user), ("DB_PASS_CMD", db_pass_cmd)):
                        if ev:
                            env_prefix.append(f"{ek}={shlex.quote(ev)}")
                    p_args = []
                    if db_via == "pod":
                        p_args += ["--pod", ns, pod_name]
                        if ctr and ctr_count > 1:
                            p_args += ["-c", ctr]
                    if dbname:
                        p_args.append(dbname)
                    cmd_str = (" ".join(env_prefix) + " " if env_prefix else "") + "bash -s -- " + " ".join(shlex.quote(x) for x in p_args)
                    return run_cmd(ssh_base(ssh_host, ctrl_path) + [cmd_str], stdin_text=probe_db_src, timeout=30)

                rc_db0, out_db0, _ = run_probe_db("")
                db0 = parse_sections(out_db0)
                if rc_db0 != 0 or kv_get(db0, "_root", "db_login", "") != "ok":
                    target["DB_TABLES"] = [t for t in repo_table_refs if t.lower() not in MIGRATION_TABLES]
                    target["DB_TABLES_VERIFIED"] = "no"
                    facts["db_needs_container_inspect"] = True
                    checks["数据库"] = {"status": "需留意", "text": f"连库失败（{out_db0.strip().splitlines()[0] if out_db0.strip() else '未知错误'}）"}
                    add_suggestion("配置可用的 MySQL 访问路径", f"当前 {db_via} 侧连库失败，无法实查表清单；请确认凭据/socket 后重跑。")
                else:
                    dbs = kv_get(db0, "_root", "databases", "").split()
                    db_name = args.db or prev.get("DB_NAME", "")
                    if not db_name:
                        if len(dbs) == 1:
                            db_name = dbs[0]
                        else:
                            # 尝试按 hint 匹配库名
                            hint_low = {h.lower() for h in hints}
                            matched_dbs = [d for d in dbs if d.lower() in hint_low]
                            if len(matched_dbs) == 1:
                                db_name = matched_dbs[0]
                    if not db_name:
                        res = {
                            "status": "need_choice",
                            "choice_type": "database",
                            "local_hostname": local_host,
                            "B_NAME": b_name,
                            "candidates": dbs,
                            "message": "发现多个业务库，请让用户确认后传 --db <库名> 重跑",
                        }
                        if args.json:
                            print(json.dumps(res, ensure_ascii=False, indent=2))
                        else:
                            print(f"NEED_CHOICE(database): 发现多个 MySQL 库：{', '.join(dbs)}，请询问用户确认后传 --db <库名> 重跑。")
                        sys.exit(2)

                    rc_db1, out_db1, _ = run_probe_db(db_name)
                    db1 = parse_sections(out_db1)
                    db_tables_all = []
                    for sec_name, sec_data in db1.items():
                        if sec_name.startswith(f"库 {db_name} 的表"):
                            for tk in sec_data["_kv"]:
                                m = re.match(r"^table\[(.+)\]$", tk)
                                if m:
                                    db_tables_all.append(m.group(1))

                    excluded_mig = [t for t in db_tables_all if t.lower() in MIGRATION_TABLES]
                    non_mig = [t for t in db_tables_all if t.lower() not in MIGRATION_TABLES]
                    repo_ref_set = {r.lower() for r in repo_table_refs}
                    is_dedicated = db_name.lower() in {h.lower() for h in hints}

                    if is_dedicated:
                        my_tables = non_mig
                    else:
                        my_tables = [t for t in non_mig if t.lower() in repo_ref_set]
                        if not my_tables and not repo_ref_set:
                            my_tables = non_mig

                    if not my_tables and not args.db and not sql_files and not db_drivers:
                        target["DB_TABLES"] = []
                        checks["数据库"] = {"status": "不涉及", "text": "库中无匹配本服务的表"}
                    else:
                        # 相似前缀但未在 repo 引用的表
                        slug = re.sub(r"\.service$", "", svc_name.lower())
                        extra_similar = [
                            t for t in non_mig
                            if t not in my_tables and (t.lower().startswith(slug + "_") or t.lower().startswith(repo_name.lower() + "_"))
                        ]
                        if extra_similar:
                            add_suggestion(
                                f"确认是否归属本服务的表：{', '.join(extra_similar)}",
                                "这些表前缀相似但代码未引用，已暂不纳入写白名单。",
                            )

                        # mysqldump / socket 检查
                        dump_test = kv_get(db1, f"库 {db_name} 的表", "mysqldump_test", "")
                        sock_val = kv_get(db1, "_root", "socket", "")
                        if dump_test.startswith("FAILED"):
                            if sock_val and not db_socket:
                                db_socket = sock_val
                                if db_host and db_host != "localhost":
                                    db_host = ""
                                add_suggestion(f"已自动补充 DB_SOCKET={sock_val}", f"mysqldump 默认未找到 socket（{dump_test}），已切换为显式 socket。")
                            else:
                                add_risk("修复 mysqldump 连通性", "写库前自动快照会失败", dump_test, "检查 mysqldump 客户端与 socket/端口配置", "D db-snapshot test")

                        # 外键风险：其他表/其他库指向本服务的表
                        my_set = set(my_tables)
                        ext_fks = []
                        for sec_name, sec_data in db1.items():
                            if sec_name.startswith("外键"):
                                for line in sec_data["_lines"]:
                                    if not line.startswith("fk: ") or "（无）" in line:
                                        continue
                                    fk_expr = line[4:].strip()
                                    m = re.match(r"^([^.]+)\.([^.]+)\.([^\s]+)\s*->\s*([^.]+)\.([^.]+)\.([^\s]+)$", fk_expr)
                                    if m:
                                        src_db, src_tbl, _, dst_db, dst_tbl, _ = m.groups()
                                        if dst_db == db_name and dst_tbl in my_set and (src_db != db_name or src_tbl not in my_set):
                                            ext_fks.append(fk_expr)
                        if ext_fks:
                            add_risk(
                                "db-reset 前注意外部外键引用",
                                "其他服务/其他库的表通过外键指向本服务表，清空会破坏关联数据",
                                "; ".join(ext_fks[:5]),
                                "执行 db-reset 前先确认上游关联表影响",
                                "D db-tables 核对外键提示",
                            )

                        # 权限检查
                        grants = "\n".join(db1.get("当前账号的权限", {}).get("_lines", []))
                        if grants and "ALL PRIVILEGES" not in grants.upper():
                            miss_p = [p for p in ("INSERT", "UPDATE", "DELETE", "DROP") if p not in grants.upper()]
                            if miss_p:
                                add_suggestion(f"数据库账号缺少写权限：{', '.join(miss_p)}", "只读查询可用，但 db-mock / db-reset 会失败，需 DBA 授权。")

                        # 自动匹配 DB_SEED / DB_MOCK_DIR
                        db_seed = prev.get("DB_SEED", "")
                        if not db_seed:
                            for f in sql_files:
                                if re.search(r"(^|/)seed[^/]*\.sql$", f, re.I):
                                    db_seed = f
                                    break
                        db_mock_dir = prev.get("DB_MOCK_DIR", "")
                        if not db_mock_dir:
                            for d in db_dirs:
                                if re.search(r"(^|/)mocks?/$", d, re.I):
                                    db_mock_dir = d.rstrip("/")
                                    break
                        if not db_seed or not db_mock_dir:
                            miss_assets = [x for x, v in (("db/seed.sql", db_seed), ("db/mock/", db_mock_dir)) if not v]
                            add_suggestion(f"补充测试数据文件：{'、'.join(miss_assets)}", "缺少时 db-reset 只清空表、db-mock 需手动传文件路径。")

                        target.update({
                            "DB_KIND": "mysql",
                            "DB_VIA": db_via,
                            "DB_HOST": db_host,
                            "DB_PORT": db_port,
                            "DB_SOCKET": db_socket,
                            "DB_USER": db_user,
                            "DB_PASS_CMD": db_pass_cmd,
                            "DB_NAME": db_name,
                            "DB_TABLES": my_tables,
                            "DB_TABLES_VERIFIED": "yes",
                            "DB_SEED": db_seed,
                            "DB_MOCK_DIR": db_mock_dir,
                        })
                        mig_note = f"，已排除迁移元表 {', '.join(excluded_mig)}" if excluded_mig else ""
                        checks["数据库"] = {
                            "status": "需留意" if ext_fks else "正常",
                            "text": f"MySQL `{db_name}`（{db_via}），{len(my_tables)} 张业务表已实查（{', '.join(my_tables)}）{mig_note}",
                        }
                        facts["db"] = f"MySQL `{db_name}`（{db_via}）· 表：`{', '.join(my_tables)}`{mig_note}"

        return finish(args, local_host, target, blockers, risks, suggestions, checks, facts)
    finally:
        cleanup_ctrl()


def finish(args, local_host, target, blockers, risks, suggestions, checks, facts):
    status = "blocked" if blockers else "ready"
    payload = {
        **target,
        "status": status,
        "blockers": [f"{b['id']}：{b['title']}" for b in blockers],
        "risks": [f"{r['id']}：{r['title']}" for r in risks],
        "local_hostname": local_host,
        "checks": checks,
        "blocker_details": blockers,
        "risk_details": risks,
        "suggestions": suggestions,
        "facts": facts,
    }
    if args.json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        sys.exit(0 if status == "ready" else 1)

    b_name = target.get("B_NAME", target.get("SSH_HOST", ""))
    verdict = "**阻塞**" if status == "blocked" else "**就绪**"
    summary_tail = (
        f"还差 {len(blockers)} 项阻塞需处理，修好后再生成运维 skill。"
        if status == "blocked"
        else ("可以生成运维 skill" + (f"，另有 {len(risks)} 项风险需留意。" if risks else "。"))
    )
    print(f"{verdict} — {local_host} → {b_name}（ssh 别名 `{target.get('SSH_HOST')}`）：{summary_tail}")
    print("\n| 范围 | 状态 | 说明 |")
    print("|---|---|---|")
    for scope, info in checks.items():
        print(f"| {scope} | {info['status']} | {info['text']} |")
    if facts.get("target"):
        print(f"\n目标：{facts['target']}")
    if blockers or risks:
        print("\n## 需要处理")
        for item in blockers + risks:
            print(f"\n### {item['id']}：{item['title']}")
            print(f"- **影响**：{item['impact']}")
            print(f"- **证据**：{item['evidence']}")
            print(f"- **修复**：{item['fix']}")
            print(f"- **验证**：{item['verify']}")
    if suggestions:
        print("\n## 可选改进")
        for s in suggestions:
            print(f"- **{s['id']}：{s['title']}** — {s['detail']}")
    if facts.get("db_needs_container_inspect"):
        print("\n## 待补充探查（数据库）")
        print(f"- container_my_cnf: {facts.get('container_my_cnf') or '无'}")
        print(f"- container_mysql_hosts: {facts.get('container_mysql_hosts') or '无'}")
        print("- 请只读检查容器内服务配置、启动脚本或凭据工具后，带 `--db-via pod --db-host ... --db-user ... --db-pass-cmd ...` 重跑 doctor.py。")
    if status == "ready":
        print("\n## 传递给 ops-skill-gen 的目标参数")
        clean_target = {k: v for k, v in payload.items() if k.isupper() or k in ("audited_at", "status", "blockers", "risks")}
        print(json.dumps(clean_target, ensure_ascii=False))
    sys.exit(0 if status == "ready" else 1)


if __name__ == "__main__":
    main()
