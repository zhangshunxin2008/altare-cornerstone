#!/usr/bin/env bash
set -Eeuo pipefail

readonly CS_HOME="/cshome/jazmin_server_jdk10"
readonly DATA_HOME="/data/cornerstone"
readonly MYSQL_DATA="${DATA_HOME}/mysql"
readonly RUN_DIR="${DATA_HOME}/run"
readonly LOG_DIR="${DATA_HOME}/log"
readonly FILE_STORAGE_DIR="${DATA_HOME}/file_storage"
readonly MYSQL_SOCKET="${RUN_DIR}/mysqld.sock"
readonly DB_NAME="cornerstone"
readonly DB_USER="cornerstone"
readonly PASSWORD_FILE="${DATA_HOME}/db-password"
readonly BIZ_NAME="CornerstoneBizSystem"
readonly WEB_NAME="CornerstoneWebSystem"
readonly BIZ_PORT="8887"
readonly WEB_PORT="8888"

umask 027
mkdir -p "${MYSQL_DATA}" "${RUN_DIR}" "${LOG_DIR}" "${FILE_STORAGE_DIR}"
chmod 0755 "${RUN_DIR}"

# Keep application logs and uploaded files on the persistent /data volume.
link_data_dir() {
    local name="$1"
    if [[ -L "${CS_HOME}/${name}" ]]; then
        return 0
    fi
    if [[ -e "${CS_HOME}/${name}" ]]; then
        rm -rf "${CS_HOME:?}/${name}"
    fi
    ln -s "${DATA_HOME}/${name}" "${CS_HOME}/${name}"
}
link_data_dir log
link_data_dir file_storage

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
# 256M buffer pool keeps MariaDB + two JVMs comfortably inside the 4 GiB instance.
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
    --innodb-buffer-pool-size=256M \
    --max-connections=100 \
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

# JVM options live in the baked instance env files instead of JAVA_TOOL_OPTIONS:
# the vendor jazmin launcher hardcodes G1GC, so an extra GC selection flag breaks startup.
echo "[start] Starting Cornerstone..."
cd "${CS_HOME}"

# The vendor launcher sends the JVM's stdout/stderr to /dev/null. Keep it in the
# persistent log directory so JVM-level startup failures are visible.
if grep -q '">/dev/null 2>&1 &"' "${CS_HOME}/jazmin"; then
    sed -i 's#">/dev/null 2>&1 &"#">> /data/cornerstone/log/${INSTANCE_NAME}.console.log 2>\&1 \&"#' "${CS_HOME}/jazmin"
fi

instance_pid() {
    cat "${CS_HOME}/instance/$1/jazmin.pid" 2>/dev/null || true
}

stop_instance() {
    local instance="$1"
    local pid

    pid="$(instance_pid "${instance}")"
    if [[ -z "${pid}" ]] || ! kill -0 "${pid}" 2>/dev/null; then
        return 0
    fi

    kill -TERM "${pid}" 2>/dev/null || true
    for _ in $(seq 1 20); do
        if ! kill -0 "${pid}" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    kill -KILL "${pid}" 2>/dev/null || true
}

wait_for_instance() {
    local instance="$1"
    local port="$2"
    local timeout="$3"
    local waited=0
    local pid

    while (( waited < timeout )); do
        pid="$(instance_pid "${instance}")"
        if [[ -z "${pid}" ]] || ! kill -0 "${pid}" 2>/dev/null; then
            echo "[fatal] ${instance} exited during startup."
            return 1
        fi
        if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
            echo "[ready] ${instance} is listening on ${port} (pid ${pid})."
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done
    echo "[fatal] ${instance} did not listen on ${port} within ${timeout}s."
    return 1
}

dump_application_logs() {
    echo "[logs] Memory usage:"
    free -m 2>/dev/null || true
    echo "[logs] Java processes:"
    ps -eo pid,ppid,rss,etime,args 2>/dev/null | grep -E "jazmin|MariaDB|mariadbd" | grep -v grep || true
    for instance in "${BIZ_NAME}" "${WEB_NAME}"; do
        echo "[logs] Last 40 lines of ${instance}.console.log"
        tail -n 40 "${LOG_DIR}/${instance}.console.log" 2>&1 || true
        echo "[logs] Last 80 lines of ${instance}.log"
        tail -n 80 "${LOG_DIR}/${instance}.log" 2>&1 || true
    done
}

start_cornerstone() {
    cd "${CS_HOME}"
    local attempt
    local ready=false

    # The bundled Oracle JDK 10 can occasionally abort the first dynamic proxy
    # generation after a cold boot. A fresh JVM normally succeeds, so retry
    # inside this container before asking Altare to restart the whole instance.
    for attempt in $(seq 1 3); do
        echo "[start] Cornerstone startup attempt ${attempt}/3..."
        source ./writecof.sh "${BIZ_NAME}"
        source ./writecof.sh "${WEB_NAME}"

        ./jazmin restartbg "${BIZ_NAME}"
        if ! wait_for_instance "${BIZ_NAME}" "${BIZ_PORT}" 300; then
            dump_application_logs
            stop_instance "${BIZ_NAME}"
            stop_instance "${WEB_NAME}"
            sleep 3
            continue
        fi

        ./jazmin restartbg "${WEB_NAME}"
        if ! wait_for_instance "${WEB_NAME}" "${WEB_PORT}" 300; then
            dump_application_logs
            stop_instance "${BIZ_NAME}"
            stop_instance "${WEB_NAME}"
            sleep 3
            continue
        fi

        ready=true
        break
    done

    if [[ "${ready}" != "true" ]]; then
        echo "[fatal] Cornerstone failed after three startup attempts." >&2
        return 1
    fi

    echo "[ready] Cornerstone is up."
    while true; do
        for instance in "${BIZ_NAME}" "${WEB_NAME}"; do
            pid="$(instance_pid "${instance}")"
            if [[ -z "${pid}" ]] || ! kill -0 "${pid}" 2>/dev/null; then
                echo "[fatal] ${instance} is no longer running."
                dump_application_logs
                return 1
            fi
        done
        sleep 10
    done
}

start_cornerstone &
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
    for instance in "${BIZ_NAME}" "${WEB_NAME}"; do
        pid="$(instance_pid "${instance}")"
        if [[ -n "${pid}" ]]; then
            kill "${pid}" 2>/dev/null || true
        fi
    done
    kill "${NGINX_PID}" "${CORNERSTONE_PID}" 2>/dev/null || true
    if [[ -n "${CLOUDFLARED_PID}" ]]; then
        kill "${CLOUDFLARED_PID}" 2>/dev/null || true
    fi
    kill "${MARIADB_PID}" 2>/dev/null || true
}
trap cleanup TERM INT

if wait -n "${MARIADB_PID}" "${CORNERSTONE_PID}" "${NGINX_PID}"; then
    EXIT_CODE=0
else
    EXIT_CODE=$?
fi
echo "[stop] A required process exited with code ${EXIT_CODE}."
dump_application_logs
exit "${EXIT_CODE}"
