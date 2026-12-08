#!/usr/bin/env python3
"""把 assets/ops-skill 模板渲染成 repo 里的项目专用运维 skill（部署 + 排查）。

默认生成位置：<repo>/.agents/skills/<服务名>-ops/
.agents/skills/ 是 Codex、Cursor、pi、dsh 等 Coding Agent 共同读取的位置。Claude Code 读 .claude/skills/，
用 --link .claude/skills 建相对符号链接即可。

本脚本只写生成的 skill 目录和 --link 指定的符号链接，不修改 AGENTS.md、CLAUDE.md 等指令文件，也不写 .remote-ops/。

用法示例:
  # 直接从 ops-doctor 管道生成（推荐，不落盘中间文件）
  python3 ../ops-doctor/scripts/doctor.py --repo . --host b --json | python3 render_ops_skill.py --repo . --from -
  # 同时让 Claude Code 发现它
  python3 render_ops_skill.py --repo . --from - --link .claude/skills
  # 只看和已有版本的差异，不写文件
  python3 render_ops_skill.py --repo . --from - --diff
  # 更新已有 <svc>-ops 的个别参数（自动读取已有 deploy.sh 作为默认值）
  python3 render_ops_skill.py --repo . --set API_PORT=9090 --diff
  # 从指定 JSON 文件或全部用 --set 指定
  python3 render_ops_skill.py --repo . --from target.json --force
"""
import argparse
import datetime
import glob
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from typing import NoReturn

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATE_DIR = os.path.join(HERE, "..", "assets", "ops-skill")

REQUIRED = ["SSH_HOST", "NS", "SELECTOR", "SERVICE", "LANG", "GOARCH", "B_ARCH", "K3S_VERSION", "PERSISTENT"]
LANG_REQUIRED = {"go": ["REMOTE_BIN", "GO_PKG"], "py": ["REMOTE_SRC", "PY_SRC"]}
PLACEHOLDER = re.compile(r"\{\{([A-Z0-9_]+)\}\}")
MAX_NAME = 64  # Agent Skills 规范：name 不超过 64 个字符


def die(msg) -> NoReturn:
    print(f"!! {msg}", file=sys.stderr)
    sys.exit(1)


def yes(val):
    return str(val).strip().lower() in ("yes", "true", "1")


def load_existing_deploy_cfg(repo, skills_dir):
    """从 repo 已有的 <skills_dir>/*-ops/scripts/deploy.sh 读取现有目标配置作为默认值。"""
    pat = os.path.join(repo, skills_dir, "*-ops", "scripts", "deploy.sh")
    matches = sorted(glob.glob(pat))
    if len(matches) != 1:
        return None, {}
    path = matches[0]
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
                m_def = re.match(r"^\$\{[A-Z0-9_]+:-([^}]*)\}", raw_v)
                if m_def:
                    val = m_def.group(1)
                else:
                    try:
                        tokens = shlex.split(raw_v, comments=True)
                        val = tokens[0] if tokens else ""
                    except ValueError:
                        val = raw_v.split("#", 1)[0].strip().strip("'\"")
                if k == "LANG_KIND":
                    cfg["LANG"] = val
                elif k == "PY_UNPACK":
                    cfg["HAS_TAR"] = "yes" if val == "tar" else "no"
                else:
                    cfg[k] = val
    except OSError:
        return None, {}
    return path, cfg


def load_source(repo, from_file, skills_dir):
    """读取目标数据：支持 --from -（stdin JSON）、--from <文件>，或回退读取已有 deploy.sh。"""
    if from_file == "-":
        try:
            data = json.load(sys.stdin)
        except ValueError as e:
            die(f"从 stdin 解析 JSON 失败：{e}")
        src_label = "stdin"
    elif from_file:
        try:
            with open(from_file, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError) as e:
            die(f"读取 {from_file} 失败：{e}")
        src_label = os.path.relpath(from_file, repo)
    else:
        path, data = load_existing_deploy_cfg(repo, skills_dir)
        if not path:
            return None, {}
        return os.path.relpath(path, repo), data

    status = data.get("status")
    if status and status != "ready":
        blockers = data.get("blockers") or ["（未列出原因）"]
        die(f"诊断状态为 {status}，还有阻塞项未修复：\n   - " + "\n   - ".join(blockers)
            + "\n   请先修复阻塞项并重新诊断，就绪后再生成。")
    return src_label, data


def build_values(handoff, pairs, repo):
    # 只取大写键（模板变量），audited_at、status 等元信息忽略
    v = {k: "" if val is None else " ".join(map(str, val)) if isinstance(val, list) else str(val)
         for k, val in handoff.items() if k.isupper()}
    for pair in pairs:
        key, sep, val = pair.partition("=")
        if not sep:
            die(f"--set 需要 KEY=VALUE 格式：{pair}")
        v[key.strip()] = val

    lang = v.get("LANG", "")
    if lang not in LANG_REQUIRED:
        die(f"LANG 必须是 go 或 py，当前是 {lang!r}")
    missing = [k for k in REQUIRED + LANG_REQUIRED[lang] if not v.get(k)]
    if missing:
        die("缺少必填项：" + ", ".join(missing) + "（请通过 doctor.py --json | render_ops_skill.py --from - 或 --set 传入）")

    for k in ("CONTAINER", "SERVICE_PEERS", "REMOTE_BIN", "REMOTE_SRC", "GO_PKG", "PY_SRC", "PY_BIN", "API_PORT",
              "DB_KIND", "DB_VIA", "DB_HOST", "DB_PORT", "DB_SOCKET", "DB_USER", "DB_PASS_CMD",
              "DB_NAME", "DB_TABLES", "DB_TABLES_VERIFIED", "DB_SEED", "DB_MOCK_DIR"):
        v.setdefault(k, "")

    # 伴随服务规范化（空格或逗号分隔，去重且不包含主服务本身）
    peers = []
    for p in v["SERVICE_PEERS"].replace(",", " ").split():
        if p and p != v["SERVICE"] and p not in peers:
            peers.append(p)
    v["SERVICE_PEERS"] = " ".join(peers)
    v["SERVICE_PEERS_NOTE"] = f"，伴随服务 {'、'.join(f'`{p}`' for p in peers)}" if peers else ""

    # kubectl exec --quiet 是 Kubernetes 1.28 引入的参数，低版本（如 k3s 1.26）不传
    km = re.search(r"v?(\d+)\.(\d+)", v.get("K3S_VERSION", ""))
    v["EXEC_QUIET"] = "--quiet" if km and (int(km.group(1)), int(km.group(2))) >= (1, 28) else ""

    # 由已有值推导出来的项
    slug = re.sub(r"\.service$", "", v["SERVICE"].lower())
    slug = re.sub(r"[^a-z0-9]+", "-", slug).strip("-")
    v.setdefault("SERVICE_SLUG", slug)
    v["SKILL_NAME"] = f"{v['SERVICE_SLUG']}-ops"
    if not v["SERVICE_SLUG"] or len(v["SKILL_NAME"]) > MAX_NAME:
        die(f"skill 名 {v['SKILL_NAME']!r} 不合规（需要 1-{MAX_NAME} 个字符），用 --set SERVICE_SLUG=短名 指定")
    if not v.get("B_NAME"):  # 交接文件没有 B 的主机名时，用 SSH 别名称呼它
        v["B_NAME"] = v["SSH_HOST"]
    v["GEN_DATE"] = datetime.date.today().isoformat()
    v["API_PORT_DESC"] = f"`{v['API_PORT']}`，来自服务进程监听端口" if v["API_PORT"] else "未探查到，调接口时用 `API_PORT=端口` 指定"
    c = v["CONTAINER"]
    v["C_FLAG"] = f"-c {c} " if c else ""
    v["CONTAINER_NOTE"] = f"，容器 `{c}`" if c else ""

    # 容器里没有 tar 时用容器内 python（python3 或 python）的 tarfile 解包
    v["PY_UNPACK"] = "tar" if yes(v.get("HAS_TAR", "yes")) else "python"

    if lang == "go":
        v["PY_BIN"] = ""
        v["TARGET_PATH"] = v["REMOTE_BIN"]
        v["TARGET_DESC"] = f"Go 二进制 `{v['REMOTE_BIN']}`，本机编译 `{v['GO_PKG']}`，GOARCH={v['GOARCH']}"
        v["DEPLOY_SCOPE"] = "按工作区编译，未提交的修改和未跟踪的 `.go` 文件都会编译进去"
        # 按本机已装的工具生成。repo 没有 .golangci 配置时只报相对 HEAD 新增的问题，不被存量告警挡住
        steps = ["go vet ./..."]
        if shutil.which("golangci-lint"):
            has_cfg = any(os.path.exists(os.path.join(repo, f".golangci.{ext}")) for ext in ("yml", "yaml", "toml", "json"))
            steps.append("golangci-lint run ./..." if has_cfg else "golangci-lint run --new-from-rev=HEAD ./...")
        steps.append("go test ./...")
        v.setdefault("CHECK_CMD", " && ".join(steps))
    else:
        pybin = v["PY_BIN"] or "python3"
        v["PY_BIN"] = pybin
        v["TARGET_PATH"] = v["REMOTE_SRC"]
        v["TARGET_DESC"] = f"Python 源码目录 `{v['REMOTE_SRC']}`，来自本地 `{v['PY_SRC']}`"
        v["DEPLOY_SCOPE"] = (f"推送 `{v['PY_SRC']}` 下 git 跟踪的文件和未被 `.gitignore` 忽略的新文件；"
                             "被忽略的 `.env`、日志和 `.pyc` 不推送，本地已删除的文件也不会从容器里删除")
        is_py2 = bool(re.search(r"(^|/)python2(\.\d+)?$", pybin))
        if not is_py2 and shutil.which(pybin):
            ver = subprocess.run([pybin, "--version"], capture_output=True, text=True)
            is_py2 = (ver.stdout + ver.stderr).strip().startswith("Python 2.")
        if is_py2:
            # Python 2 不支持 PYTHONPYCACHEPREFIX 和 ruff，用 py_compile 写临时文件避免污染源码目录
            v.setdefault(
                "CHECK_CMD",
                f'{pybin} -B -c "import os,py_compile,sys; [py_compile.compile(os.path.join(r,f), \'/tmp/py2check.pyc\', doraise=True) '
                f'for r,_,fs in os.walk(sys.argv[1]) for f in fs if f.endswith(\'.py\')]" {v["PY_SRC"]}',
            )
        else:
            # .pyc 写到临时目录，不弄脏 repo；ruff 按本机是否已装决定
            steps = [f"PYTHONPYCACHEPREFIX=/tmp/pycache {pybin} -m compileall -q {v['PY_SRC']}"]
            if shutil.which("ruff"):
                steps.append(f"ruff check {v['PY_SRC']}")
            v.setdefault("CHECK_CMD", " && ".join(steps))
    if yes(v["PERSISTENT"]):
        v["PERSISTENCE_NOTE"] = "部署目标在持久卷上，Pod 重建后仍然保留"
    else:
        v["PERSISTENCE_NOTE"] = (f"部署目标在容器可写层，Pod 重建、更新 Deployment 或 {v['B_NAME']} 重启后"
                                 "会恢复为镜像版本，需要重新部署")
    set_db_values(v)
    # 诊断时记录、尚未处理的风险写进生成的 skill，部署和排查时能看到，例如“部署后还要重启另一个服务”
    risks = [str(r) for r in handoff.get("risks") or [] if str(r).strip()]
    v["RISKS_SECTION"] = ("\n## 已知风险\n\n"
                          f"诊断（{handoff.get('audited_at', '日期未知')}）时记录、尚未处理。做相关操作前先对照，涉及时告诉用户；"
                          "风险已处理时，重新诊断并生成本 skill 即可去掉这一节。\n\n"
                          + "".join(f"- {r}\n" for r in risks)) if risks else ""
    return v


IDENT = re.compile(r"^[A-Za-z0-9_$]+$")
MIGRATION_TABLES = {
    "migrate_version", "alembic_version", "schema_migrations",
    "flyway_schema_history", "django_migrations", "goose_db_version",
    "ar_internal_metadata", "knex_migrations", "knex_migrations_lock",
    "typeorm_migrations", "prisma_migrations", "_prisma_migrations",
}


def set_db_values(v):
    """数据库相关的值。本服务没有表时 DB_NAME 置空，生成的 skill 里不出现数据库内容。"""
    raw_tables = v["DB_TABLES"].replace(",", " ").split()  # 逗号或空格分隔都行
    skipped_mig = [t for t in raw_tables if t.lower() in MIGRATION_TABLES]
    kept_tables = [t for t in raw_tables if t.lower() not in MIGRATION_TABLES]
    if skipped_mig:
        print(f"==> 注意：已自动从 DB_TABLES 排除迁移元表 {' '.join(skipped_mig)}，避免 db-reset 清空迁移记录")
    tables = " ".join(kept_tables)
    v["DB_TABLES"] = tables
    if not v["DB_NAME"] or not tables:
        for k in ("DB_VIA", "DB_HOST", "DB_PORT", "DB_SOCKET", "DB_USER", "DB_PASS_CMD",
                  "DB_NAME", "DB_TABLES", "DB_SEED", "DB_MOCK_DIR",
                  "DB_DESC", "DB_SECTION", "DB_DEBUG_ROW", "DB_ACCESS_DESC"):
            v[k] = ""
        v["DB_PASS_CMD_SH"] = "''"
        return
    if v["DB_KIND"] not in ("", "mysql"):
        die(f"DB_KIND={v['DB_KIND']!r}：目前只支持 MySQL（5.7 / 8.0）")
    via = (v["DB_VIA"] or "host").strip().lower()
    if via not in ("host", "pod"):
        die(f"DB_VIA={via!r}：只能是 host 或 pod")
    v["DB_VIA"] = via
    if v["DB_PORT"] and not v["DB_PORT"].isdigit():
        die(f"DB_PORT={v['DB_PORT']!r}：必须是数字")
    if v["DB_SOCKET"] and v["DB_HOST"] and v["DB_HOST"] != "localhost":
        print(f"==> 注意：同时设置了 DB_SOCKET={v['DB_SOCKET']} 和 DB_HOST={v['DB_HOST']}，mysql/mysqldump 传非 localhost 的 -h 时会优先走 TCP 忽略 -S；走 socket 请留空 DB_HOST")
    v["DB_PASS_CMD_SH"] = shlex.quote(v["DB_PASS_CMD"])
    bad = [x for x in [v["DB_NAME"], *kept_tables] if not IDENT.match(x)]
    if bad:
        die(f"库名或表名只能包含字母、数字、下划线：{bad}")

    # 生成人类可读的访问路径说明
    parts = [f"在目标 Pod 容器内执行 `mysql`" if via == "pod" else f"通过 `ssh {v['SSH_HOST']}` 在 {v['B_NAME']} 上执行 `mysql`"]
    if v["DB_SOCKET"]:
        parts.append(f"socket `{v['DB_SOCKET']}`")
    if v["DB_HOST"]:
        addr = f"{v['DB_HOST']}:{v['DB_PORT']}" if v["DB_PORT"] else v["DB_HOST"]
        parts.append(f"地址 `{addr}`")
    if v["DB_USER"]:
        parts.append(f"用户 `{v['DB_USER']}`")
    if v["DB_PASS_CMD"]:
        parts.append(f"凭据由 `{v['DB_PASS_CMD']}` 动态获取")
    else:
        parts.append("凭据取自默认配置或 `~/.my.cnf`")
    v["DB_ACCESS_DESC"] = "，".join(parts)

    v["DB_DEBUG_ROW"] = ("| 接口返回的数据不对、列表为空 | `D api <路径>` 看返回 | "
                         "`D db \"SELECT …\"` 查对应记录，分清数据问题还是代码问题，见 `references/db.md` |")
    v["DB_DESC"] = "，以及查本服务的表、导 mock 数据、重置测试数据"
    tl = "、".join(f"`{x}`" for x in kept_tables)
    seed = f"`{v['DB_SEED']}`" if v["DB_SEED"] else "未配置（`D db-reset` 只清空）"
    mock = f"`{v['DB_MOCK_DIR']}/`" if v["DB_MOCK_DIR"] else "未配置（`D db-mock` 直接传文件路径）"
    verified_note = "（**注意：表清单尚未进库实查核对，先跑 `D db-tables` 确认**）" if v["DB_TABLES_VERIFIED"].lower() == "no" else ""
    v["DB_SECTION"] = f"""## 数据库

MySQL 库 `{v['DB_NAME']}`（{v['DB_ACCESS_DESC']}）。本服务的表：{tl}{verified_note}；种子数据：{seed}；mock 数据：{mock}。

| 命令 | 作用 |
|---|---|
| `D db "SELECT * FROM {kept_tables[0]} ORDER BY id DESC LIMIT 20"` | 只读查询，任意表 |
| `D db-tables` | 本服务各表行数 |
| `D db-mock [文件]` | 导入 mock SQL；不带参数列出可用文件 |
| `D db-reset` | 清空本服务的表并导入种子数据 |
| `D db-restore [快照]` | 恢复快照，默认最近一次 |

写命令只能写本服务的表，执行前自动快照，`D db-restore` 可撤销。写完向用户汇报：每张表的行数（前 → 后）、快照名、撤销命令。用法细节和数据异常的排查见 `references/db.md`。
"""


def render(text, v, where):
    leftover = sorted({m for m in PLACEHOLDER.findall(text) if m not in v})
    if leftover:
        die(f"{where} 里有未提供值的占位符：{', '.join(leftover)}")
    return PLACEHOLDER.sub(lambda m: v[m.group(1)], text)


def write_tree(root, outputs):
    for rel, content in outputs:
        out = os.path.join(root, rel)
        os.makedirs(os.path.dirname(out), exist_ok=True)
        with open(out, "w", encoding="utf-8") as f:
            f.write(content)


def link_state(link_path, dest):
    """返回 link_path 的状态：missing / ours / other。"""
    if not os.path.lexists(link_path):
        return "missing"
    if os.path.islink(link_path) and os.path.realpath(link_path) == os.path.realpath(dest):
        return "ours"
    return "other"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--set", action="append", default=[], metavar="KEY=VALUE")
    ap.add_argument("--risk", action="append", default=[], metavar="TEXT", help="附加一条已知风险（可重复）")
    ap.add_argument("--from", dest="from_file", help="输入 JSON 路径，传 '-' 表示从 stdin 读取（如 doctor.py --json 管道）")
    ap.add_argument("--skills-dir", default=".agents/skills", help="生成到哪个 skills 目录（相对 repo），默认 .agents/skills")
    ap.add_argument("--link", action="append", default=[], metavar="DIR",
                    help="在这个 skills 目录下建符号链接指向生成的 skill，可重复，例如 .claude/skills")
    ap.add_argument("--diff", action="store_true", help="只显示与已有版本的差异，不写文件")
    ap.add_argument("--force", action="store_true", help="目标目录或 --link 位置已有其他内容时覆盖")
    args = ap.parse_args()

    repo = os.path.abspath(args.repo)
    src_label, handoff = load_source(repo, args.from_file, args.skills_dir)
    if args.risk:
        handoff = dict(handoff)
        handoff["risks"] = list(handoff.get("risks") or []) + list(args.risk)
    if src_label:
        print(f"==> 配置来源：{src_label}")
    v = build_values(handoff, args.set, repo)
    skill_rel = os.path.join(args.skills_dir, v["SKILL_NAME"])
    v["SKILL_DIR"] = skill_rel
    dest = os.path.join(repo, skill_rel)
    links = [os.path.join(repo, d, v["SKILL_NAME"]) for d in args.link]

    # 先全部渲染到内存，确认没有遗漏的占位符后再写文件，避免写出半成品
    outputs = []
    for root, _, files in os.walk(TEMPLATE_DIR):
        for name in files:
            src = os.path.join(root, name)
            rel = os.path.relpath(src, TEMPLATE_DIR)
            if rel.endswith(".tmpl"):  # 模板以 .tmpl 结尾，避免被 Agent 当成第二个 skill 加载
                rel = rel[: -len(".tmpl")]
            if rel == os.path.join("references", "db.md") and not v["DB_NAME"]:
                continue  # 本服务不涉及数据库
            with open(src, encoding="utf-8") as f:
                outputs.append((rel, render(f.read(), v, rel)))

    if args.diff:
        if not os.path.exists(dest):
            print(f"{skill_rel} 还不存在，直接生成即可")
            return
        with tempfile.TemporaryDirectory() as tmp:
            write_tree(tmp, outputs)
            r = subprocess.run(["diff", "-ru", "-I", "ops-skill-gen 于", dest, tmp], capture_output=True, text=True)
            print(f"对比对象：{skill_rel}")
            print(r.stdout.replace(tmp, "<新生成>").replace(repo + os.sep, "") or "与已有版本没有差异（生成日期除外）")
        return

    # 先检查所有冲突，全部通过再动文件
    if os.path.exists(dest) and not args.force:
        die(f"{skill_rel} 已存在。先用 --diff 看差异，经用户同意后再加 --force 覆盖")
    for lp in links:
        if link_state(lp, dest) == "other" and not args.force:
            die(f"{os.path.relpath(lp, repo)} 已有其他内容。先用 --diff 看差异，经用户同意后加 --force，会把它换成符号链接")

    if os.path.exists(dest):
        shutil.rmtree(dest)
    write_tree(dest, outputs)
    script = os.path.join(dest, "scripts", "deploy.sh")
    os.chmod(script, 0o755)
    r = subprocess.run(["bash", "-n", script], capture_output=True, text=True)
    if r.returncode != 0:
        die(f"deploy.sh 语法检查失败：{r.stderr.strip()}")

    made_links = []
    for lp in links:
        state = link_state(lp, dest)
        if state == "ours":
            made_links.append(lp)
            continue
        if state == "other":
            if os.path.isdir(lp) and not os.path.islink(lp):
                shutil.rmtree(lp)
            else:
                os.remove(lp)
        os.makedirs(os.path.dirname(lp), exist_ok=True)
        os.symlink(os.path.relpath(dest, os.path.dirname(lp)), lp)  # 相对链接，repo 换位置后仍有效
        made_links.append(lp)

    print(f"==> 已生成 {skill_rel}/")
    for rel, _ in sorted(outputs):
        print(f"    {rel}")
    for lp in made_links:
        print(f"==> 符号链接 {os.path.relpath(lp, repo)} -> {os.readlink(lp)}")
    if v["LANG"] == "py" and v["PY_UNPACK"] != "tar":
        print("==> 容器里没有 tar，Python 代码改用容器内 python3 / python 解包")
    if v["SERVICE_PEERS"]:
        print(f"==> 伴随服务：{v['SERVICE_PEERS']}（主服务重启存活后联动重启）")
    if v["DB_NAME"]:
        print(f"==> 数据库：{v['DB_NAME']}（{v['DB_VIA']}），本服务的表：{v['DB_TABLES']}")
        if v["DB_TABLES_VERIFIED"].lower() == "no":
            print("==> 注意：DB_TABLES 尚未进库实查核对，生成后请执行 deploy.sh db-tables 确认")
        for k in ("DB_SEED", "DB_MOCK_DIR"):
            if v[k] and not os.path.exists(os.path.join(repo, v[k])):
                print(f"==> 注意：{k}={v[k]} 在 repo 里不存在")
    else:
        print("==> 本服务不涉及数据库（没有 DB_NAME 或 DB_TABLES），生成的 skill 里没有数据库内容")
    if not v["API_PORT"]:
        print("==> 没有服务端口（API_PORT），api 子命令需要在调用时用 API_PORT=端口 指定")


if __name__ == "__main__":
    main()
