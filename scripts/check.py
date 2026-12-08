#!/usr/bin/env python3
"""检查本仓库所有 skill 是否符合 Agent Skills 规范，以及仓库级约定。只用标准库。

    python3 scripts/check.py          # 检查，有错误时退出码为 1
    python3 scripts/check.py --fix    # 把共享文件从源 skill 同步到副本后再检查

检查内容：
  - frontmatter：name 与目录同名、只含小写字母数字和连字符、≤64 字符；description 1–1024 字符、
    不含尖括号；只用规范及本仓库允许的字段；compatibility ≤500 字符；disable-model-invocation 仅限 true/false
  - SKILL.md 正文不超过 500 行
  - skill 目录里没有 AGENTS.md / CLAUDE.md（skill 不应带 Agent 指令文件）
  - marketplace.json 里列出的路径都存在，每个 skill 都属于某个分组
  - SHARED 里的共享文件各份内容一致
  - 所有 .sh 通过 bash -n，所有 .py 能编译
"""
import json
import os
import py_compile
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SKILLS = os.path.join(ROOT, "skills")

# 每个 skill 都要能单独安装，所以共用的文件在各 skill 里各放一份。
# 格式：相对路径 -> [源 skill, 副本 skill...]（按 skill 名）。改文件时改源 skill 里的那份，再跑 --fix。
SHARED = {
    "scripts/probe_pod.sh": ["ops-doctor", "ops-skill-gen"],
    "references/handoff.md": ["ops-doctor", "ops-skill-gen"],
}

ALLOWED_KEYS = {
    "name",
    "description",
    "license",
    "compatibility",
    "metadata",
    "allowed-tools",
    "disable-model-invocation",
}
NAME_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")

errors, warnings = [], []


def err(msg):
    errors.append(msg)


def frontmatter(path):
    """解析 SKILL.md 开头的 YAML frontmatter。只支持本仓库用到的写法：顶层 `key: value`，
    metadata 下一层缩进的 `key: value`。"""
    text = open(path, encoding="utf-8").read()
    m = re.match(r"^---\n(.*?)\n---\n(.*)$", text, re.S)
    if not m:
        return None, text
    fm, current = {}, None
    for line in m.group(1).splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if line.startswith((" ", "\t")) and current == "metadata":
            k, _, v = line.strip().partition(":")
            fm["metadata"][k.strip()] = v.strip().strip("'\"")
            continue
        k, _, v = line.partition(":")
        current = k.strip()
        v = v.strip()
        fm[current] = {} if current == "metadata" and not v else v.strip("'\"")
    return fm, m.group(2)


def find_skills():
    """skills/ 下所有含 SKILL.md 的目录（目前是 skills/<分组>/<skill>/），返回 {名字: 绝对路径}。"""
    found = {}
    for dirpath, dirs, files in os.walk(SKILLS):
        if "SKILL.md" in files:
            name = os.path.basename(dirpath)
            if name in found:
                err(f"skill 重名：{os.path.relpath(found[name], ROOT)} 和 {os.path.relpath(dirpath, ROOT)}")
            found[name] = dirpath
            dirs[:] = []  # skill 里面不再找
    return found


def check_skill(name, d):
    path = os.path.join(d, "SKILL.md")
    fm, body = frontmatter(path)
    where = os.path.relpath(path, ROOT)
    if fm is None:
        return err(f"{where}：缺少 --- 包围的 frontmatter")
    for k in sorted(set(fm) - ALLOWED_KEYS):
        err(f"{where}：字段 {k} 不在 Agent Skills 规范里（允许：{', '.join(sorted(ALLOWED_KEYS))}）")
    n = fm.get("name", "")
    if n != name:
        err(f"{where}：name 是 '{n}'，必须和目录名 '{name}' 相同")
    if not NAME_RE.match(n) or len(n) > 64:
        err(f"{where}：name 只能用小写字母、数字和单个连字符，且不超过 64 字符")
    desc = fm.get("description", "")
    if not 1 <= len(desc) <= 1024:
        err(f"{where}：description 长度 {len(desc)}，必须在 1–1024 之间")
    if re.search(r"[<>]", desc):
        err(f"{where}：description 里不能有尖括号")
    if len(fm.get("compatibility", "")) > 500:
        err(f"{where}：compatibility 超过 500 字符")
    dmi = fm.get("disable-model-invocation")
    if dmi is not None and dmi not in ("true", "false"):
        err(f"{where}：disable-model-invocation 只能是 true 或 false，当前是 '{dmi}'")
    lines = body.count("\n") + 1
    if lines > 500:
        warnings.append(f"{where}：正文 {lines} 行，建议不超过 500 行，细节放进 references/")
    for bad in ("AGENTS.md", "CLAUDE.md"):
        for dirpath, _, files in os.walk(d):
            if bad in files:
                err(f"{os.path.relpath(os.path.join(dirpath, bad), ROOT)}：skill 里不应带 Agent 指令文件")


def check_marketplace(skills):
    path = os.path.join(ROOT, ".claude-plugin", "marketplace.json")
    try:
        m = json.load(open(path, encoding="utf-8"))
    except (OSError, ValueError) as e:
        return err(f".claude-plugin/marketplace.json：{e}")
    grouped = set()
    for p in m.get("plugins", []):
        for s in p.get("skills", []):
            rel = os.path.normpath(s)
            if not os.path.isfile(os.path.join(ROOT, rel, "SKILL.md")):
                err(f"marketplace.json：分组 {p['name']} 列出的 {s} 不存在")
            grouped.add(os.path.basename(rel))
            if not rel.startswith(os.path.join("skills", p["name"]) + os.sep):
                warnings.append(f"marketplace.json：分组 {p['name']} 的 {s} 不在 skills/{p['name']}/ 下")
        if not p.get("version"):
            warnings.append(f"marketplace.json：分组 {p['name']} 没有 version")
    for n in sorted(set(skills) - grouped):
        warnings.append(f"{os.path.relpath(skills[n], ROOT)} 不属于 marketplace.json 里的任何分组，用 Claude Code 插件方式装不到它")


def check_shared(skills, fix):
    for rel, (src, *copies) in SHARED.items():
        if src not in skills or any(c not in skills for c in copies):
            err(f"SHARED[{rel}] 里的 skill 不存在：{[src, *copies]}")
            continue
        a = os.path.join(skills[src], rel)
        for c in copies:
            b = os.path.join(skills[c], rel)
            if os.path.isfile(b) and open(a, "rb").read() == open(b, "rb").read():
                continue
            if fix:
                shutil.copy2(a, b)
                print(f"同步  {os.path.relpath(a, ROOT)} → {os.path.relpath(b, ROOT)}")
            else:
                err(f"{os.path.relpath(b, ROOT)} 和 {os.path.relpath(a, ROOT)} 不一致（改源文件后运行 --fix）")


def check_syntax():
    with tempfile.TemporaryDirectory() as tmp:
        for dirpath, dirs, files in os.walk(ROOT):
            dirs[:] = [x for x in dirs if x not in (".git", "runs", "__pycache__", "node_modules")]
            for f in files:
                p = os.path.join(dirpath, f)
                rel = os.path.relpath(p, ROOT)
                if f.endswith(".sh"):
                    r = subprocess.run(["bash", "-n", p], capture_output=True, text=True)
                    if r.returncode:
                        err(f"{rel}：bash -n 失败：{r.stderr.strip()}")
                elif f.endswith(".py"):
                    try:
                        py_compile.compile(p, cfile=os.path.join(tmp, "x.pyc"), doraise=True)
                    except py_compile.PyCompileError as e:
                        err(f"{rel}：{e.msg.strip()}")


def main():
    fix = "--fix" in sys.argv
    skills = find_skills()
    names = sorted(skills)
    if fix:
        check_shared(skills, True)
    for n in names:
        check_skill(n, skills[n])
    check_marketplace(skills)
    check_shared(skills, False)
    check_syntax()
    for w in warnings:
        print(f"注意  {w}")
    for e in errors:
        print(f"错误  {e}")
    print(f"{len(names)} 个 skill：{', '.join(names)}；{len(errors)} 个错误，{len(warnings)} 个提醒")
    sys.exit(1 if errors else 0)


if __name__ == "__main__":
    main()
