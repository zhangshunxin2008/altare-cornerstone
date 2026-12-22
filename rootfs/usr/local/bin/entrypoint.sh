#!/usr/bin/env bash
set -Eeuo pipefail

readonly CS_HOME="/cshome/jazmin_server_jdk10"
readonly DATA_HOME="/data/cornerstone"
readonly MYSQL_DATA="${DATA_HOME}/mysql"
readonly RUN_DIR="${DATA_HOME}/run"
readonly MYSQL_SOCKET="${RUN_DIR}/mysqld.sock"
readonly DB_NAME="cornerstone"
readonly DB_USER="cornerstone"
readonly PASSWORD_FILE="${DATA_HOME}/db-password"

umask 027
mkdir -p "${MYSQL_DATA}" "${RUN_DIR}"
chmod 0755 "${RUN_DIR}"

if [[ ! -s "${PASSWORD_FILE}" ]]; then
    od -An -tx1 -N24 /dev/urandom | tr -d ' \n' > "${PASSWORD_FILE}"
    chmod 0600 "${PASSWORD_FILE}"
fi
readonly DB_PASSWORD="$(<"${PASSWORD_FILE}")"

if [[ "$(id -u)" == "0" ]]; then
    chown -R mysql:mysql "${MYSQL_DATA}" "${RUN_DIR}"
fi

if [[ ! -d "${MYSQL_DATA}/mysql" ]]; then
    echo "[init] Initializing MariaDB data directory..."
    mariadb-install-db \
        --user=mysql \
        --datadir="${MYSQL_DATA}" \
        --auth-root-authentication-method=normal \
        --skip-test-db
fi

echo "[init] Starting MariaDB..."
mariadbd \
    --user=mysql \
    --datadir="${MYSQL_DATA}" \
    --socket="${MYSQL_SOCKET}" \
    --pid-file="${RUN_DIR}/mysqld.pid" \
    --bind-address=127.0.0.1 \
    --port=3306 \
    --skip-name-resolve \
    --character-set-server=utf8mb4 \
    --collation-server=utf8mb4_unicode_ci \
    --innodb-buffer-pool-size=512M \
    --max-connections=150 \
    --performance-schema=OFF \
    &
MARIADB_PID=$!

echo "[init] Waiting for MariaDB..."
for _ in $(seq 1 120); do
    if mariadb-admin --socket="${MYSQL_SOCKET}" -uroot ping --silent >/dev/null 2>&1; then
        break
    fi
    if ! kill -0 "${MARIADB_PID}" 2>/dev/null; then
        echo "[fatal] MariaDB exited during startup." >&2
        exit 1
    fi
    sleep 1
done

if ! mariadb-admin --socket="${MYSQL_SOCKET}" -uroot ping --silent >/dev/null 2>&1; then
    echo "[fatal] MariaDB did not become ready." >&2
    exit 1
fi

echo "[init] Ensuring Cornerstone database and account..."
mariadb --socket="${MYSQL_SOCKET}" -uroot <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`
    CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '${DB_USER}'@'127.0.0.1'
    IDENTIFIED BY '${DB_PASSWORD}';
ALTER USER '${DB_USER}'@'127.0.0.1'
    IDENTIFIED BY '${DB_PASSWORD}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL

TABLE_COUNT="$(
    mariadb --socket="${MYSQL_SOCKET}" -uroot -Nse \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DB_NAME}'"
)"
if [[ "${TABLE_COUNT}" == "0" ]]; then
    echo "[init] Importing Cornerstone schema and seed data..."
    mariadb --socket="${MYSQL_SOCKET}" -uroot --default-character-set=utf8mb4 \
        "${DB_NAME}" < /opt/cornerstone/db_cornerstone.sql
fi

export JAZMIN_DB_USER="${DB_USER}"
export JAZMIN_DB_PWD="${DB_PASSWORD}"
export JAZMIN_DB_DBNAME="${DB_NAME}"
export JAZMIN_DB_HOST="127.0.0.1"
export JAZMIN_DB_PORT="3306"
export JAZMIN_LOG_LEVEL="INFO"
export JAVA_TOOL_OPTIONS="-XX:ActiveProcessorCount=2 -XX:+UseSerialGC -Xms256m -Xmx1024m -Djava.awt.headless=true"

echo "[start] Starting Cornerstone..."
cd "${CS_HOME}"

start_cornerstone() {
    source ./writecof.sh CornerstoneBizSystem
    source ./writecof.sh CornerstoneWebSystem

    ./jazmin restartbg CornerstoneBizSystem
    sleep 30
    ./jazmin restartbg CornerstoneWebSystem

    while true; do
        for instance in CornerstoneBizSystem CornerstoneWebSystem; do
            instance_pid="$(cat "instance/${instance}/jazmin.pid" 2>/dev/null || true)"
            if [[ -z "${instance_pid}" ]] || ! kill -0 "${instance_pid}" 2>/dev/null; then
                echo "[fatal] ${instance} is not running."
                exit 1
            fi
        done
        sleep 10
    done
}

nice -n 10 bash -c "$(declare -f start_cornerstone); export JAVA_TOOL_OPTIONS; start_cornerstone" &
CORNERSTONE_PID=$!

echo "[start] Starting reverse proxy on port 8080..."
nginx -g 'daemon off;' &
NGINX_PID=$!

CLOUDFLARED_PID=""
if [[ -n "${TUNNEL_TOKEN:-}" ]]; then
    echo "[start] Starting Cloudflare Tunnel connector..."
    cloudflared tunnel \
        --no-autoupdate \
        --protocol http2 \
        --grace-period 30s \
        run --token "${TUNNEL_TOKEN}" &
    CLOUDFLARED_PID=$!
else
    echo "[warn] TUNNEL_TOKEN is not set; Cornerstone will run without Cloudflare Tunnel."
fi

cleanup() {
    echo "[stop] Shutting down..."
    kill "${NGINX_PID}" "${CORNERSTONE_PID}" 2>/dev/null || true
    if [[ -n "${CLOUDFLARED_PID}" ]]; then
        kill "${CLOUDFLARED_PID}" 2>/dev/null || true
    fi
    kill "${MARIADB_PID}" 2>/dev/null || true
}
trap cleanup TERM INT

dump_application_logs() {
    echo "[logs] Launcher metadata:"
    ls -l "${CS_HOME}/jazmin" || true
    file "${CS_HOME}/jazmin" || true
    sed -n '1,240p' "${CS_HOME}/jazmin" 2>&1 || true
    echo "[logs] Available application logs:"
    ls -la "${CS_HOME}/log" || true
    echo "[logs] Last 120 lines of CornerstoneBizSystem.log"
    tail -n 120 "${CS_HOME}/log/CornerstoneBizSystem.log" 2>&1 || true
    echo "[logs] Last 120 lines of CornerstoneWebSystem.log"
    tail -n 120 "${CS_HOME}/log/CornerstoneWebSystem.log" 2>&1 || true
}

if wait -n "${MARIADB_PID}" "${CORNERSTONE_PID}" "${NGINX_PID}"; then
    EXIT_CODE=0
else
    EXIT_CODE=$?
fi
echo "[stop] A required process exited with code ${EXIT_CODE}."
dump_application_logs
exit "${EXIT_CODE}"
