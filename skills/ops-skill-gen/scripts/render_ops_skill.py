#!/usr/bin/env python3
"""把 assets/ops-skill 模板渲染成 repo 里的项目专用运维 skill（部署 + 排查）。

默认生成位置：<repo>/.agents/skills/<服务名>-ops/
旧版生成的 deploy-<服务名>/ 会在重新生成时迁移（需要 --force，只删除 ops-skill-gen 生成的目录）。
.agents/skills/ 是 Codex、Cursor 等多种 Coding Agent 共同读取的位置。只从自己专属目录读 skill
的 Agent（例如 Claude Code 读 .claude/skills/），用 --link 在那个目录下建一个指向它的符号链接。

本脚本只写生成的 skill 目录和 --link 指定的符号链接，不修改任何 Agent 指令文件（AGENTS.md、CLAUDE.md 等）。

用法示例:
  # 从 remote-ops-doctor 写的交接文件生成（不传 --from 时自动找 .remote-ops/target.json）
  python3 render_ops_skill.py --repo .
  # 同时让 Claude Code 能发现它
  python3 render_ops_skill.py --repo . --link .claude/skills
  # 只看和已有版本的差异，不写文件
  python3 render_ops_skill.py --repo . --diff
  # 不用交接文件，全部用 --set 指定
  python3 render_ops_skill.py --repo . \\
    --set SSH_HOST=b --set NS=app --set SELECTOR=app=myapp --set SERVICE=myapp.service \\
    --set LANG=go --set GOARCH=amd64 --set B_ARCH=x86_64 --set K3S_VERSION="k3s v1.31.4+k3s1" \\
    --set PERSISTENT=no --set REMOTE_BIN=/usr/local/bin/myapp --set GO_PKG=./cmd/myapp
  可选: --set CONTAINER=xxx  --set CHECK_CMD="make test"  --set HAS_SHA256SUM=no ...  --force
"""
import argparse
import datetime
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from typing import NoReturn

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATE_DIR = os.path.join(HERE, "..", "assets", "ops-skill")
# 生成标记：SKILL.md 里有这句话的目录才算本脚本生成的（0.2.0 及以前生成器叫 ops-skill-gen）
GEN_MARKERS = ("ops-skill-gen 于", "deploy-skill-gen 于")

HANDOFF_PATHS = [".remote-ops/target.json", ".claude/remote-ops/target.json"]  # 新位置优先，旧位置兼容
REQUIRED = ["SSH_HOST", "NS", "SELECTOR", "SERVICE", "LANG", "GOARCH", "B_ARCH", "K3S_VERSION", "PERSISTENT"]
LANG_REQUIRED = {"go": ["REMOTE_BIN", "GO_PKG"], "py": ["REMOTE_SRC", "PY_SRC"]}
PLACEHOLDER = re.compile(r"\{\{([A-Z0-9_]+)\}\}")
MAX_NAME = 64  # Agent Skills 规范：name 不超过 64 个字符


def die(msg) -> NoReturn:
    print(f"!! {msg}", file=sys.stderr)
    sys.exit(1)


def yes(val):
    return str(val).strip().lower() in ("yes", "true", "1")


def load_handoff(repo, from_file):
    """读交接文件。返回 (路径, 数据)；没有交接文件时返回 (None, {})。"""
    if from_file:
        path = from_file
    else:
        path = next((os.path.join(repo, p) for p in HANDOFF_PATHS if os.path.isfile(os.path.join(repo, p))), None)
        if not path:
            return None, {}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as e:
        die(f"读取 {path} 失败：{e}")
    # schema 1（旧版）没有 status 字段，按 ready 处理
    status = data.get("status", "ready")
    if status != "ready":
        blockers = data.get("blockers") or ["（交接文件没有列出原因）"]
        die(f"{path} 的 status 是 {status}，诊断时还有阻塞项：\n   - " + "\n   - ".join(blockers)
            + "\n   修复后重新跑 remote-ops-doctor，status 变成 ready 后再生成。")
    return path, data


def build_values(handoff, pairs):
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
        die("缺少必填项：" + ", ".join(missing) + "（字段含义见 references/handoff.md）")

    for k in ("CONTAINER", "REMOTE_BIN", "REMOTE_SRC", "GO_PKG", "PY_SRC", "API_PORT",
              "DB_KIND", "DB_NAME", "DB_TABLES", "DB_SEED", "DB_MOCK_DIR"):
        v.setdefault(k, "")

    # 由已有值推导出来的项
    slug = re.sub(r"\.service$", "", v["SERVICE"].lower())
    slug = re.sub(r"[^a-z0-9]+", "-", slug).strip("-")
    v.setdefault("SERVICE_SLUG", slug)
    v["SKILL_NAME"] = f"{v['SERVICE_SLUG']}-ops"
    v["OLD_SKILL_NAME"] = f"deploy-{v['SERVICE_SLUG']}"  # 0.2.0 及以前的名字
    if not v["SERVICE_SLUG"] or len(v["SKILL_NAME"]) > MAX_NAME:
        die(f"skill 名 {v['SKILL_NAME']!r} 不合规（需要 1-{MAX_NAME} 个字符），用 --set SERVICE_SLUG=短名 指定")
    v["KUBE_HOST"] = v["SSH_HOST"]
    if not v.get("B_NAME"):  # 交接文件没有 B 的主机名时，用 SSH 别名称呼它
        v["B_NAME"] = v["SSH_HOST"]
    v["GEN_DATE"] = datetime.date.today().isoformat()
    v["API_PORT_DESC"] = f"`{v['API_PORT']}`（探查自服务进程监听的端口）" if v["API_PORT"] else "未探查到；调接口时用 `API_PORT=端口` 指定"
    c = v["CONTAINER"]
    v["C_FLAG"] = f"-c {c} " if c else ""
    v["CONTAINER_NOTE"] = f"，容器 `{c}`" if c else ""

    # 容器里缺工具时自动换成备用做法，生成后不需要再手改 deploy.sh
    if yes(v.get("HAS_SHA256SUM", "yes")):
        v["SUM_CMD"] = "sha256sum"
    elif yes(v.get("HAS_MD5SUM", "no")):
        v["SUM_CMD"] = "md5sum"
    else:
        v["SUM_CMD"] = ""  # deploy.sh 会跳过校验，并打印提示
    v["PY_SYNC"] = "tar" if yes(v.get("HAS_TAR", "yes")) else "cat"

    if lang == "go":
        v["TARGET_PATH"] = v["REMOTE_BIN"]
        v["TARGET_DESC"] = f"Go 二进制 `{v['REMOTE_BIN']}`（本机编译 `{v['GO_PKG']}`，GOARCH={v['GOARCH']}）"
        v.setdefault("CHECK_CMD", "go vet ./... && go test ./...")
    else:
        v["TARGET_PATH"] = v["REMOTE_SRC"]
        v["TARGET_DESC"] = f"Python 源码目录 `{v['REMOTE_SRC']}`（来自本地 `{v['PY_SRC']}`）"
        # .pyc 写到临时目录，不弄脏 repo；本机没装 ruff 时跳过并提示，而不是让检查直接失败
        v.setdefault("CHECK_CMD", f"PYTHONPYCACHEPREFIX=/tmp/pycache python3 -m compileall -q {v['PY_SRC']} && "
                                  f"if command -v ruff >/dev/null; then ruff check {v['PY_SRC']}; else echo '未安装 ruff，跳过'; fi")
    if yes(v["PERSISTENT"]):
        v["PERSISTENCE_NOTE"] = "部署目标在持久卷上，Pod 重建后仍然保留"
    else:
        v["PERSISTENCE_NOTE"] = (f"部署目标在容器可写层，Pod 重建（删除 Pod、更新 Deployment、{v['B_NAME']} 重启）后"
                                 "会恢复成镜像里的版本，需要重新部署")
    set_db_values(v)
    return v


IDENT = re.compile(r"^[A-Za-z0-9_$]+$")


def set_db_values(v):
    """数据库相关的值。本服务没有表时 DB_NAME 置空，生成的 skill 里不出现数据库内容。"""
    tables = " ".join(v["DB_TABLES"].replace(",", " ").split())  # 逗号或空格分隔都行
    v["DB_TABLES"] = tables
    if not v["DB_NAME"] or not tables:
        v["DB_NAME"] = v["DB_TABLES"] = v["DB_SEED"] = v["DB_MOCK_DIR"] = ""
        v["DB_DESC"] = v["DB_SECTION"] = v["DB_DEBUG_ROW"] = ""
        return
    if v["DB_KIND"] not in ("", "mysql"):
        die(f"DB_KIND={v['DB_KIND']!r}：目前只支持 MySQL（5.7 / 8.0）")
    bad = [x for x in [v["DB_NAME"], *tables.split()] if not IDENT.match(x)]
    if bad:
        die(f"库名或表名只能包含字母、数字、下划线：{bad}")
    v["DB_DEBUG_ROW"] = ("| 接口返回的数据不对、列表为空 | `D api <路径>` 看返回 | "
                         "`D db \"SELECT …\"` 查对应的记录，分清是数据问题还是代码问题，见 `references/db.md` |")
    v["DB_DESC"] = f"数据库：查询库 {v['DB_NAME']} 里本服务的表，导入 mock 数据，重置测试数据。"
    tl = "、".join(f"`{x}`" for x in tables.split())
    seed = f"`{v['DB_SEED']}`" if v["DB_SEED"] else "未配置（`D db-reset` 只清空，不导入）"
    mock = f"`{v['DB_MOCK_DIR']}/`" if v["DB_MOCK_DIR"] else "未配置（`D db-mock` 时直接给出文件路径）"
    v["DB_SECTION"] = f"""## 数据库

{v['B_NAME']} 本机上的 MySQL，库 `{v['DB_NAME']}`。这个库所有服务共用，本服务的表是 {tl}；其他服务的表只能查，不能写。种子数据：{seed}；mock 数据：{mock}。

| 要做的事 | 命令 |
|---|---|
| 查数据（只读） | `D db "SELECT * FROM {tables.split()[0]} ORDER BY id DESC LIMIT 20"` |
| 本服务各表有多少行 | `D db-tables` |
| 导入 mock 数据 | `D db-mock` 列出文件，再 `D db-mock --write <文件>` |
| 清空并恢复成种子数据 | `D db-reset --write` |
| 撤销上一次写操作 | `D db-restore --write` |

查数据随时可以。带 `--write` 的命令会改动所有服务共用的库：先告诉用户要做什么、影响哪些表，用户同意后再执行。用法细节、安全检查和快照的位置见 `references/db.md`。
"""


def render(text, v, where):
    leftover = sorted({m for m in PLACEHOLDER.findall(text) if m not in v})
    if leftover:
        die(f"{where} 里有未提供值的占位符：{', '.join(leftover)}")
    return PLACEHOLDER.sub(lambda m: v[m.group(1)], text)


def is_generated(path):
    """目录里的 SKILL.md 带生成标记（GEN_MARKERS），才算本脚本生成的。"""
    try:
        with open(os.path.join(path, "SKILL.md"), encoding="utf-8") as f:
            text = f.read()
        return any(m in text for m in GEN_MARKERS)
    except OSError:
        return False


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
    ap.add_argument("--from", dest="from_file", help="交接文件路径；默认依次找 " + "、".join(HANDOFF_PATHS))
    ap.add_argument("--skills-dir", default=".agents/skills", help="生成到哪个 skills 目录（相对 repo），默认 .agents/skills")
    ap.add_argument("--link", action="append", default=[], metavar="DIR",
                    help="在这个 skills 目录下建符号链接指向生成的 skill，可重复，例如 .claude/skills")
    ap.add_argument("--diff", action="store_true", help="只显示与已有版本的差异，不写文件")
    ap.add_argument("--force", action="store_true", help="目标目录或 --link 位置已有其他内容时覆盖")
    args = ap.parse_args()

    repo = os.path.abspath(args.repo)
    handoff_path, handoff = load_handoff(repo, args.from_file)
    if handoff_path:
        print(f"==> 交接文件：{os.path.relpath(handoff_path, repo)}（诊断于 {handoff.get('audited_at', '未知')}）")
    v = build_values(handoff, args.set)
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

    # 旧版：名字是 deploy-<服务名>，可能是 .agents/skills/ 或 .claude/skills/ 下的真实目录或符号链接
    legacy_all = []
    for d in dict.fromkeys([args.skills_dir, ".claude/skills", *args.link]):
        lp = os.path.join(repo, d, v["OLD_SKILL_NAME"])
        if os.path.lexists(lp):
            legacy_all.append(lp)
    # 指向生成目录的链接、悬空链接、带生成标记的目录算旧版；用户手写的同名 skill 不动
    legacy_ours = [lp for lp in legacy_all if is_generated(lp) or (os.path.islink(lp) and not os.path.exists(lp))]
    legacy_foreign = [lp for lp in legacy_all if lp not in legacy_ours]
    legacy_dir = next((lp for lp in legacy_ours if os.path.isdir(lp)), None)

    if args.diff:
        base = dest if os.path.exists(dest) else legacy_dir
        if not base:
            print(f"{skill_rel} 还不存在，直接生成即可")
            return
        with tempfile.TemporaryDirectory() as tmp:
            write_tree(tmp, outputs)
            r = subprocess.run(["diff", "-ru", "-I", "-skill-gen 于", base, tmp], capture_output=True, text=True)
            print(f"对比对象：{os.path.relpath(base, repo)}")
            print(r.stdout.replace(tmp, "<新生成>").replace(repo + os.sep, "") or "与已有版本没有差异（生成日期除外）")
        return

    # 先检查所有冲突，全部通过再动文件
    if os.path.exists(dest) and not args.force:
        die(f"{skill_rel} 已存在。先用 --diff 看差异，经用户同意后再加 --force 覆盖")
    if legacy_ours and not args.force:
        die("旧版生成的 skill 还在：" + "、".join(os.path.relpath(lp, repo) for lp in legacy_ours)
            + f"。新版改名为 {v['SKILL_NAME']}（部署和排查合在一起）。先用 --diff 看差异，"
            "经用户同意后加 --force：会删除这些旧版目录和链接，避免两个 skill 同时被触发")
    for lp in links:
        if link_state(lp, dest) == "other" and not args.force:
            die(f"{os.path.relpath(lp, repo)} 已有其他内容。先用 --diff 看差异，经用户同意后加 --force，会把它换成符号链接")

    for lp in sorted(legacy_ours, key=os.path.islink, reverse=True):  # 先删链接，再删目录
        if os.path.islink(lp):
            os.remove(lp)
        elif os.path.isdir(lp):
            shutil.rmtree(lp)
        print(f"==> 已删除旧版 {os.path.relpath(lp, repo)}")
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
        os.symlink(os.path.relpath(dest, os.path.dirname(lp)), lp)  # 相对链接，repo 换位置或被别人 clone 后仍有效
        made_links.append(lp)

    print(f"==> 已生成 {skill_rel}/")
    for rel, _ in sorted(outputs):
        print(f"    {rel}")
    for lp in made_links:
        print(f"==> 符号链接 {os.path.relpath(lp, repo)} -> {os.readlink(lp)}")
    if v["SUM_CMD"] != "sha256sum":
        print(f"==> 容器里没有 sha256sum，上传校验改用：{v['SUM_CMD'] or '（跳过校验）'}")
    if v["LANG"] == "py" and v["PY_SYNC"] == "cat":
        print("==> 容器里没有 tar，Python 代码改为逐个文件写入（较慢）")
    for lp in legacy_foreign:
        print(f"==> 注意：{os.path.relpath(lp, repo)} 不是 ops-skill-gen 生成的，没有动它。"
              f"它和 {v['SKILL_NAME']} 都管部署，Agent 可能选错，请用户决定是否保留")
    if v["DB_NAME"]:
        print(f"==> 数据库：{v['DB_NAME']}，本服务的表：{v['DB_TABLES']}")
        for k in ("DB_SEED", "DB_MOCK_DIR"):
            if v[k] and not os.path.exists(os.path.join(repo, v[k])):
                print(f"==> 注意：{k}={v[k]} 在 repo 里不存在")
    else:
        print("==> 本服务不涉及数据库（没有 DB_NAME 或 DB_TABLES），生成的 skill 里没有数据库内容")
    if not v["API_PORT"]:
        print("==> 没有服务端口（API_PORT），api 子命令需要在调用时用 API_PORT=端口 指定")


if __name__ == "__main__":
    main()
