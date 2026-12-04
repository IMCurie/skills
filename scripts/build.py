#!/usr/bin/env python3
"""打包，产物在 dist/（不进 git）。先跑 check.py，有错误就不打包。

    python3 scripts/build.py               # 所有分组 + 所有单个 skill
    python3 scripts/build.py remote-ops    # 只打这一组

产物：
  dist/<分组>-<版本>.zip   插件包：.claude-plugin/plugin.json + skills/<name>/...
                           claude.ai 上传插件、或别人不用 git 时安装用
  dist/skills/<name>.zip   单个 skill：<name>/SKILL.md ...，claude.ai「上传 skill」用
plugin.json 由 .claude-plugin/marketplace.json 里对应的分组生成，版本号只在那里维护。
"""
import json
import os
import subprocess
import sys
import zipfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
DIST = os.path.join(ROOT, "dist")
SKIP_DIRS = {"__pycache__", ".git"}
SKIP_FILES = {".DS_Store", ".installed-from"}


def add_tree(z, src, arc_prefix):
    for dirpath, dirs, files in os.walk(src):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS)
        for f in sorted(files):
            if f in SKIP_FILES or f.endswith(".pyc"):
                continue
            p = os.path.join(dirpath, f)
            arc = os.path.join(arc_prefix, os.path.relpath(p, src))
            info = zipfile.ZipInfo(arc, date_time=(2026, 1, 1, 0, 0, 0))  # 固定时间，同样内容打出同样的包
            info.external_attr = (os.stat(p).st_mode & 0o777 | 0o100000) << 16  # 保留可执行位
            info.compress_type = zipfile.ZIP_DEFLATED
            with open(p, "rb") as fh:
                z.writestr(info, fh.read())


def main():
    r = subprocess.run([sys.executable, os.path.join(ROOT, "scripts", "check.py")])
    if r.returncode:
        sys.exit("check.py 有错误，没有打包")
    market = json.load(open(os.path.join(ROOT, ".claude-plugin", "marketplace.json"), encoding="utf-8"))
    wanted = set(sys.argv[1:])
    plugins = [p for p in market["plugins"] if not wanted or p["name"] in wanted]
    if wanted - {p["name"] for p in plugins}:
        sys.exit(f"marketplace.json 里没有分组：{', '.join(wanted - {p['name'] for p in plugins})}")
    os.makedirs(os.path.join(DIST, "skills"), exist_ok=True)

    for p in plugins:
        manifest = {k: p[k] for k in ("name", "version", "description", "keywords") if k in p}
        manifest["author"] = p.get("author", market["owner"])
        out = os.path.join(DIST, f"{p['name']}-{p.get('version', '0.0.0')}.zip")
        with zipfile.ZipFile(out, "w") as z:
            z.writestr(".claude-plugin/plugin.json", json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
            for s in p["skills"]:
                rel = os.path.normpath(s)
                add_tree(z, os.path.join(ROOT, rel), os.path.join("skills", os.path.basename(rel)))
                single = os.path.join(DIST, "skills", os.path.basename(rel) + ".zip")
                with zipfile.ZipFile(single, "w") as zs:
                    add_tree(zs, os.path.join(ROOT, rel), os.path.basename(rel))
        print(f"==> {os.path.relpath(out, ROOT)}（{len(p['skills'])} 个 skill）")
    print(f"==> 单个 skill：{os.path.relpath(os.path.join(DIST, 'skills'), ROOT)}/")


if __name__ == "__main__":
    main()
