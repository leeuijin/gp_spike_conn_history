#!/usr/bin/env bash

source /usr/local/greenplum-db/greenplum_path.sh

# ==========================================
# 환경 및 임계치 변수 설정
# ==========================================
PGHOST="localhost"
PGPORT="5432"
PGUSER="gpadmin"
PGDATABASE="gpadmin"

THRESHOLD_PCT=80
RETENTION_DAYS=14
SLEEP_INTERVAL=5

# ==========================================
# 1. 단일 커넥션 파이프(FIFO) 설정 및 초기화
# ==========================================
PIPE_DIR=$(mktemp -d)
SQL_PIPE="${PIPE_DIR}/psql_in.fifo"
mkfifo "${SQL_PIPE}"

# 스크립트 종료(Ctrl+C, kill 등) 시 백그라운드 psql 및 임시 파일 정리
cleanup() {
    echo "\q" >&3 2>/dev/null
    exec 3>&- 2>/dev/null
    wait "${PSQL_PID}" 2>/dev/null
    rm -rf "${PIPE_DIR}"
    exit 0
}
trap cleanup EXIT INT TERM

# 단일 psql 백그라운드 실행 (파이프를 표준 입력으로 대기)
psql -h "${PGHOST}" -p "${PGPORT}" -U "${PGUSER}" -d "${PGDATABASE}" -X -q < "${SQL_PIPE}" &
PSQL_PID=$!

# 파일 디스크립터 3번을 파이프 쓰기 전용으로 오픈 (연결 유지 핵심)
exec 3> "${SQL_PIPE}"

# 초기화 SQL 실행
cat ./init.sql >&3

# ==========================================
# 2. 무한 루프 (기존 커넥션 재활용)
# ==========================================
while true; do
    # psql 프로세스가 예기치 않게 죽었는지 확인
    if ! kill -0 "${PSQL_PID}" 2>/dev/null; then
        echo "[ERROR] psql connection lost. Exiting..." >&2
        exit 1
    fi

    # 단일 SQL 블록으로 묶어서 파이프로 전송
    cat <<EOF >&3
ANALYZE gp_conn_summary_history;
ANALYZE gp_conn_spike_history;

INSERT INTO gp_conn_summary_history (collect_time, total_conns, active_conns, idle_conns, max_conns, usage_pct)
SELECT
    CURRENT_TIMESTAMP,
    curr.total_conn,
    curr.active_conn,
    curr.idle_conn,
    max_c.max_conn,
    ROUND((curr.total_conn::numeric / max_c.max_conn::numeric) * 100, 2) AS usage_pct
FROM
    (SELECT setting::int AS max_conn FROM pg_settings WHERE name = 'max_connections') max_c,
    (SELECT
        count(*)::int AS total_conn,
        count(*) FILTER (WHERE state = 'active')::int AS active_conn,
        count(*) FILTER (WHERE state LIKE 'idle%')::int AS idle_conn
     FROM pg_stat_activity) curr;

INSERT INTO gp_conn_spike_history (
    collect_time, backend_start_sec, usename, client_addr, conn_count
)
SELECT
    s.collect_time,
    date_trunc('second', a.backend_start) AS backend_start_sec,
    a.usename,
    a.client_addr,
    COUNT(*) AS conn_count
FROM pg_stat_activity a
CROSS JOIN (
    SELECT collect_time, usage_pct
    FROM gp_conn_summary_history
    ORDER BY collect_time DESC
    LIMIT 1
) s
WHERE s.usage_pct >= ${THRESHOLD_PCT}
  AND a.pid <> pg_backend_pid()
GROUP BY
    s.collect_time,
    date_trunc('second', a.backend_start),
    a.usename,
    a.client_addr
HAVING COUNT(*) > 1;

DELETE FROM gp_conn_summary_history
WHERE collect_time < CURRENT_TIMESTAMP - INTERVAL '${RETENTION_DAYS} days';

DELETE FROM gp_conn_spike_history
WHERE collect_time < CURRENT_TIMESTAMP - INTERVAL '${RETENTION_DAYS} days';
EOF

    sleep "${SLEEP_INTERVAL}"
done
