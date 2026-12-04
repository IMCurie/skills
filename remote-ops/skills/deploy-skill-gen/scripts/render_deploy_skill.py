#!/usr/bin/env python3
"""把 assets/deploy-skill 模板渲染成 repo 里的项目专用 deploy skill。

生成位置：<repo>/.claude/skills/deploy-<服务名>/
完成后会把 CLAUDE.md 小节打印到 stdout，供询问用户后追加，本脚本不直接改 CLAUDE.md。

用法示例:
  # 从 remote-ops-audit 保存的目标信息生成（--set 可覆盖其中的值）
  python3 render_deploy_skill.py --repo . --from .claude/remote-ops/target.json
  # 只看和已有版本的差异，不写文件
  python3 render_deploy_skill.py --repo . --from .claude/remote-ops/target.json --diff
  # 不用 target.json，全部用 --set 指定
  python3 render_deploy_skill.py --repo . \
    --set SSH_HOST=b --set NS=app --set SELECTOR=app=myapp --set SERVICE=myapp \
    --set LANG=go --set GOARCH=amd64 --set B_ARCH=x86_64 --set K3S_VERSION="k3s v1.31.4+k3s1" \
    --set PERSISTENT=no --set REMOTE_BIN=/usr/local/bin/myapp --set GO_PKG=./cmd/myapp
  可选: --set CONTAINER=xxx  --set CHECK_CMD="go test ./..."  --force（覆盖已存在的目录）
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

HERE = os.path.dirname(os.path.abspath(__file__))
ASSETS = os.path.join(HERE, "..", "assets")
TEMPLATE_DIR = os.path.join(ASSETS, "deploy-skill")
CLAUDE_TMPL = os.path.join(ASSETS, "CLAUDE.md.tmpl")

REQUIRED = ["SSH_HOST", "NS", "SELECTOR", "SERVICE", "LANG", "GOARCH", "B_ARCH", "K3S_VERSION", "PERSISTENT"]
LANG_REQUIRED = {"go": ["REMOTE_BIN", "GO_PKG"], "py": ["REMOTE_SRC", "PY_SRC"]}
PLACEHOLDER = re.compile(r"\{\{([A-Z0-9_]+)\}\}")


def die(msg):
    print(f"!! {msg}", file=sys.stderr)
    sys.exit(1)


def build_values(pairs, from_file=None):
    v = {}
    if from_file:
        try:
            with open(from_file, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError) as e:
            die(f"读取 {from_file} 失败：{e}")
        # 只取大写键（模板变量），audited_at 等元信息忽略
        v.update({k: "" if val is None else str(val) for k, val in data.items() if k.isupper()})
    for pair in pairs:
        key, sep, val = pair.partition("=")
        if not sep:
            die(f"--set 需要 KEY=VALUE 格式：{pair}")
        v[key.strip()] = val

    lang = v.get("LANG", "")
    if lang not in LANG_REQUIRED:
        die("LANG 必须是 go 或 py")
    missing = [k for k in REQUIRED + LANG_REQUIRED[lang] if not v.get(k)]
    if missing:
        die("缺少必填项：" + ", ".join(missing))

    for k in ("CONTAINER", "REMOTE_BIN", "REMOTE_SRC", "GO_PKG", "PY_SRC"):
        v.setdefault(k, "")

    # 由已有值推导出来的项
    slug = re.sub(r"\.service$", "", v["SERVICE"].lower())
    v.setdefault("SERVICE_SLUG", re.sub(r"[^a-z0-9]+", "-", slug).strip("-"))
    v["SKILL_DIR"] = f".claude/skills/deploy-{v['SERVICE_SLUG']}"
    v["KUBE_HOST"] = v["SSH_HOST"]
    v["GEN_DATE"] = datetime.date.today().isoformat()
    c = v["CONTAINER"]
    v["C_FLAG"] = f"-c {c} " if c else ""
    v["CONTAINER_NOTE"] = f"，容器 `{c}`" if c else ""
    if lang == "go":
        v["TARGET_PATH"] = v["REMOTE_BIN"]
        v["TARGET_DESC"] = f"Go 二进制 `{v['REMOTE_BIN']}`（A 上编译 `{v['GO_PKG']}`，GOARCH={v['GOARCH']}）"
        v.setdefault("CHECK_CMD", "go vet ./... && go test ./...")
    else:
        v["TARGET_PATH"] = v["REMOTE_SRC"]
        v["TARGET_DESC"] = f"Python 源码目录 `{v['REMOTE_SRC']}`（来自本地 `{v['PY_SRC']}`）"
        v.setdefault("CHECK_CMD", f"python3 -m compileall -q {v['PY_SRC']} && ruff check {v['PY_SRC']}")
    if v["PERSISTENT"].lower() in ("yes", "true", "1"):
        v["PERSISTENCE_NOTE"] = "部署目标在持久卷上，Pod 重建后仍然保留"
    else:
        v["PERSISTENCE_NOTE"] = ("部署目标在容器可写层，Pod 重建（删除 Pod、更新 Deployment、B 重启）后"
                                 "会恢复成镜像里的版本，需要重新部署")
    return v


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


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", default=".")
    ap.add_argument("--set", action="append", default=[], metavar="KEY=VALUE")
    ap.add_argument("--from", dest="from_file", help="读取 target.json（remote-ops-audit 保存的目标信息）")
    ap.add_argument("--diff", action="store_true", help="只显示与已有版本的差异，不写文件")
    ap.add_argument("--force", action="store_true", help="目标目录已存在时覆盖")
    args = ap.parse_args()

    v = build_values(args.set, args.from_file)
    repo = os.path.abspath(args.repo)
    dest = os.path.join(repo, v["SKILL_DIR"])

    # 先全部渲染到内存，确认没有遗漏的占位符后再写文件，避免写出半成品
    outputs = []
    for root, _, files in os.walk(TEMPLATE_DIR):
        for name in files:
            src = os.path.join(root, name)
            rel = os.path.relpath(src, TEMPLATE_DIR)
            if rel.endswith(".tmpl"):  # 模板以 .tmpl 结尾，避免打包时被当成第二个 skill
                rel = rel[: -len(".tmpl")]
            with open(src, encoding="utf-8") as f:
                outputs.append((rel, render(f.read(), v, rel)))
    if args.diff:
        if not os.path.exists(dest):
            print(f"{os.path.relpath(dest, repo)} 还不存在，直接生成即可")
            return
        with tempfile.TemporaryDirectory() as tmp:
            write_tree(tmp, outputs)
            r = subprocess.run(["diff", "-ru", "-I", "deploy-skill-gen 于", dest, tmp],
                               capture_output=True, text=True)
            print(r.stdout.replace(tmp, "<新生成>") or "与已有版本没有差异（生成日期除外）")
        return

    if os.path.exists(dest):
        if not args.force:
            die(f"{dest} 已存在。先用 --diff 看差异、经用户同意后再加 --force 覆盖")
        shutil.rmtree(dest)
    write_tree(dest, outputs)

    script = os.path.join(dest, "scripts", "deploy.sh")
    os.chmod(script, 0o755)
    r = subprocess.run(["bash", "-n", script], capture_output=True, text=True)
    if r.returncode != 0:
        die(f"deploy.sh 语法检查失败：{r.stderr.strip()}")

    print(f"==> 已生成 {os.path.relpath(dest, repo)}/")
    for rel, _ in sorted(outputs):
        print(f"    {rel}")
    with open(CLAUDE_TMPL, encoding="utf-8") as f:
        snippet = render(f.read(), v, "CLAUDE.md.tmpl")
    print("\n==> 建议追加到 CLAUDE.md 的小节（先征得用户同意）：\n")
    print(snippet)


if __name__ == "__main__":
    main()
