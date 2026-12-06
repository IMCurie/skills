#!/usr/bin/env bash
# 只读探查 MySQL（只执行 SELECT / SHOW 与 mysqldump --no-data 连通性检查），支持宿主机或目标 Pod 容器内执行：
#   ssh <B> "bash -s -- [库名]" < probe_db.sh
#   ssh <B> "bash -s -- --pod <ns> <pod> [-c <容器>] [库名]" < probe_db.sh
# 可选连接参数（通过环境变量或命令行选项传入；留空则走 ~/.my.cnf 或默认配置）：
#   DB_HOST / -h <地址>    DB_PORT / -P <端口>    DB_SOCKET / -S <socket 路径>    DB_USER / -u <用户>
#   DB_PASS_CMD / --pass-cmd <命令>（在执行侧运行，stdout 首行作为 MYSQL_PWD）
# 不传库名时，仅验证登录并列出所有业务库、socket 路径、权限和版本。
set -u

sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

main() {
  local NS="" POD="" CTR="" DB=""
  local HOST="${DB_HOST:-}" PORT="${DB_PORT:-}" SOCKET="${DB_SOCKET:-}" USER="${DB_USER:-}" PASS_CMD="${DB_PASS_CMD:-}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --pod)
        [ $# -ge 3 ] || { echo "用法: --pod <namespace> <pod> [-c <容器>] [库名]"; exit 1; }
        NS=$2; POD=${3#pod/}; shift 3 ;;
      -c|--container)
        [ $# -ge 2 ] || { echo "缺少容器名参数"; exit 1; }
        CTR=$2; shift 2 ;;
      -h|--host)
        [ $# -ge 2 ] || { echo "缺少地址参数"; exit 1; }
        HOST=$2; shift 2 ;;
      -P|--port)
        [ $# -ge 2 ] || { echo "缺少端口参数"; exit 1; }
        PORT=$2; shift 2 ;;
      -S|--socket)
        [ $# -ge 2 ] || { echo "缺少 socket 路径参数"; exit 1; }
        SOCKET=$2; shift 2 ;;
      -u|--user)
        [ $# -ge 2 ] || { echo "缺少用户参数"; exit 1; }
        USER=$2; shift 2 ;;
      --pass-cmd)
        [ $# -ge 2 ] || { echo "缺少 --pass-cmd 参数"; exit 1; }
        PASS_CMD=$2; shift 2 ;;
      -)
        DB=""; shift ;;
      --*)
        echo "未知选项：$1"; exit 1 ;;
      *)
        if [ -z "$DB" ]; then DB=$1; shift
        else echo "多余的参数：$1"; exit 1; fi ;;
    esac
  done

  if [ -n "$DB" ]; then
    [[ $DB =~ ^[A-Za-z0-9_$]+$ ]] || { echo "库名只能包含字母、数字、下划线：$DB"; exit 1; }
  fi

  local script
  script=$(
    printf 'DB=%s\n' "$(sq "$DB")"
    printf 'DB_HOST=%s\n' "$(sq "$HOST")"
    printf 'DB_PORT=%s\n' "$(sq "$PORT")"
    printf 'DB_SOCKET=%s\n' "$(sq "$SOCKET")"
    printf 'DB_USER=%s\n' "$(sq "$USER")"
    printf 'DB_PASS_CMD=%s\n' "$(sq "$PASS_CMD")"
    if [ -n "${MYSQL_PWD:-}" ]; then
      printf 'MYSQL_PWD=%s\nexport MYSQL_PWD\n' "$(sq "$MYSQL_PWD")"
    fi
    cat <<'INNER'
export LC_ALL=C
kv() { printf '%s: %s\n' "$1" "$2"; }

cli=$(command -v mysql 2>/dev/null) || { echo "当前环境没有 mysql 客户端"; exit 1; }
dump_cli=$(command -v mysqldump 2>/dev/null || true)

if [ -n "$DB_PASS_CMD" ] && [ -z "${MYSQL_PWD:-}" ]; then
  pass_err="/tmp/probe_db_pass_err.$$"
  if pass_out=$(sh -c "$DB_PASS_CMD" </dev/null 2>"$pass_err"); then
    MYSQL_PWD=$(printf '%s\n' "$pass_out" | head -n 1 | tr -d '\r\n')
    export MYSQL_PWD
    rm -f "$pass_err"
  else
    echo "DB_PASS_CMD 执行失败：$(head -n 1 "$pass_err" 2>/dev/null)"
    rm -f "$pass_err"
    exit 1
  fi
fi

run_db_bin() {
  bin=$1; shift
  [ -n "$DB_USER" ] && set -- -u "$DB_USER" "$@"
  [ -n "$DB_SOCKET" ] && set -- -S "$DB_SOCKET" "$@"
  [ -n "$DB_PORT" ] && set -- -P "$DB_PORT" "$@"
  [ -n "$DB_HOST" ] && set -- -h "$DB_HOST" "$@"
  if command -v timeout >/dev/null 2>&1; then
    timeout 20 "$bin" "$@" </dev/null
  else
    "$bin" "$@" </dev/null
  fi
}

M() { run_db_bin "$cli" --connect-timeout=5 -N "$@"; }

if ! err=$(M -e 'SELECT 1' 2>&1 >/dev/null); then
  echo "登录失败：$(printf '%s' "$err" | head -n 1)"
  exit 1
fi

kv db_login "ok"
kv server_version "$(M -e 'SELECT VERSION()')"
sock=$(M -e 'SELECT @@socket' 2>/dev/null || true)
[ -n "$sock" ] && kv socket "$sock"
kv mysqldump "${dump_cli:-MISSING}"
kv databases "$(M -e "SELECT schema_name FROM information_schema.schemata WHERE schema_name NOT IN ('mysql','information_schema','performance_schema','sys') ORDER BY schema_name" 2>/dev/null | tr '\n' ' ')"

if [ -n "$DB" ]; then
  printf '\n## 库 %s 的表（行数是 information_schema 的估算值）\n' "$DB"
  tables_out=$(M -e "SELECT table_name, IFNULL(table_rows,0), IFNULL(engine,'-'), ROUND((data_length+index_length)/1024)
        FROM information_schema.tables WHERE table_schema='$DB' ORDER BY table_name")
  printf '%s\n' "$tables_out" | awk -F'\t' 'NF {printf "table[%s]: rows~%s engine=%s kb=%s\n", $1, $2, $3, $4}'
  mig=$(printf '%s\n' "$tables_out" | awk -F'\t' 'tolower($1) ~ /^(migrate_version|alembic_version|schema_migrations|flyway_schema_history|django_migrations|goose_db_version|ar_internal_metadata|knex_migrations|knex_migrations_lock|typeorm_migrations|_?prisma_migrations)$/ {print $1}' | tr '\n' ' ')
  [ -n "$mig" ] && kv migration_tables "${mig% }（迁移元表，勿放入 DB_TABLES 避免 db-reset 清空）"

  # 顺手实测 mysqldump 能否以相同参数连通（提前发现 mysqldump 找不到 socket 报 2002 的问题）
  if [ -n "$dump_cli" ]; then
    first_tbl=$(printf '%s\n' "$tables_out" | awk -F'\t' 'NF {print $1; exit}')
    if [ -n "$first_tbl" ]; then
      cs=$("$dump_cli" --help 2>/dev/null | grep -q column-statistics && echo --column-statistics=0)
      if err=$(run_db_bin "$dump_cli" $cs --no-data --single-transaction --no-tablespaces "$DB" "$first_tbl" 2>&1 >/dev/null); then
        kv mysqldump_test "ok"
      else
        hint=""
        [ -n "$sock" ] && [ -z "$DB_SOCKET" ] && hint="（可设 DB_SOCKET=$sock 重试）"
        kv mysqldump_test "FAILED: $(printf '%s' "$err" | head -n 1)$hint"
      fi
    fi
  fi

  printf '\n## 外键（含跨库指向本库的外键：库.表.列 -> 目标库.表.列）\n'
  fk=$(M -e "SELECT CONCAT(table_schema,'.',table_name,'.',column_name,' -> ',referenced_table_schema,'.',referenced_table_name,'.',referenced_column_name)
             FROM information_schema.key_column_usage
             WHERE (table_schema='$DB' OR referenced_table_schema='$DB') AND referenced_table_name IS NOT NULL
             ORDER BY table_schema, table_name")
  printf '%s\n' "${fk:-（无）}" | sed 's/^/fk: /'
fi

printf '\n## 当前账号的权限\n'
M -e 'SHOW GRANTS' 2>&1 | sed 's/^/grant: /'
INNER
  )

  if [ -n "$POD" ]; then
    local K=""
    if timeout 15 kubectl get --raw /version >/dev/null 2>&1; then K="kubectl"
    elif timeout 15 sudo -n k3s kubectl get --raw /version >/dev/null 2>&1; then K="sudo -n k3s kubectl"
    else echo "kubectl 不可用（免 sudo 和 sudo -n k3s kubectl 都失败）"; exit 1; fi
    local C=()
    [ -n "$CTR" ] && C=(-c "$CTR")
    printf '%s\n' "$script" | $K -n "$NS" exec -i "$POD" ${C[@]+"${C[@]}"} -- sh -s
  else
    printf '%s\n' "$script" | sh -s
  fi
}

main "$@" </dev/null
