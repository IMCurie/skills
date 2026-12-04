#!/usr/bin/env bash
# 在数据库所在的机器上只读执行，探查某个库：
#   ssh <B> "bash -s -- <库名>" < probe_db.sh
# 账号密码来自那台机器上登录用户的 ~/.my.cnf。只执行 SELECT / SHOW。
set -u

main() {
  DB=${1:-}
  [[ $DB =~ ^[A-Za-z0-9_$]+$ ]] || { echo "用法: bash -s -- <库名>（只能包含字母、数字、下划线）"; exit 1; }
  export LC_ALL=C
  kv() { printf '%s: %s\n' "$1" "$2"; }
  cli=$(command -v mysql) || { echo "这台机器上没有 mysql 客户端"; exit 1; }
  M() { timeout 20 "$cli" --connect-timeout=5 -N "$@"; }
  M -e 'SELECT 1' >/dev/null 2>&1 || { echo "登录失败：$(M -e 'SELECT 1' 2>&1 | head -1)"; exit 1; }

  printf '\n## 库 %s 的表（行数是 information_schema 的估算值）\n' "$DB"
  M -e "SELECT table_name, IFNULL(table_rows,0), IFNULL(engine,'-'), ROUND((data_length+index_length)/1024)
        FROM information_schema.tables WHERE table_schema='$DB' ORDER BY table_name" \
    | awk -F'\t' '{printf "table[%s]: rows~%s engine=%s kb=%s\n", $1, $2, $3, $4}'

  printf '\n## 外键（表.列 -> 被引用的表.列）\n'
  fk=$(M -e "SELECT CONCAT(table_name,'.',column_name,' -> ',referenced_table_name,'.',referenced_column_name)
             FROM information_schema.key_column_usage
             WHERE table_schema='$DB' AND referenced_table_name IS NOT NULL ORDER BY table_name")
  printf '%s\n' "${fk:-（无）}" | sed 's/^/fk: /'

  printf '\n## 当前账号的权限\n'
  M -e 'SHOW GRANTS' 2>&1 | sed -E "s/IDENTIFIED BY PASSWORD '[^']*'/IDENTIFIED BY PASSWORD '***'/; s/^/grant: /"
  kv server_version "$(M -e 'SELECT VERSION()')"
  kv mysqldump "$(command -v mysqldump || echo MISSING)"
}

main "$@" </dev/null
