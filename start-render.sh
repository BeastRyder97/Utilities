
#!/bin/sh

set -eu

# ============================================================
# REQUIRED ENVIRONMENT VARIABLES
# ============================================================

: "${TS_AUTHKEY:?TS_AUTHKEY is missing}"
: "${MYSQL_TAILSCALE_HOST:?MYSQL_TAILSCALE_HOST is missing}"

# ============================================================
# CONFIGURATION
# ============================================================

TS_DIR="/tmp/tailscale"

TS_SOCKET="$TS_DIR/tailscaled.sock"
TS_STATE="$TS_DIR/tailscaled.state"
TS_LOG="$TS_DIR/tailscaled.log"

BRIDGE_SCRIPT="/usr/local/bin/mysql-tailscale-proxy.py"
BRIDGE_LOG="/tmp/mysql-tailscale-proxy.log"

BRIDGE_HOST="127.0.0.1"
BRIDGE_PORT="13306"

TS_PID=""
BRIDGE_PID=""
BRIDGE_LOG_PID=""
TOMCAT_PID=""

# ============================================================
# CLEANUP
# ============================================================

cleanup() {
    trap - TERM INT EXIT

    echo "Stopping Render services..."

    for PID in "$TOMCAT_PID" "$BRIDGE_LOG_PID" "$BRIDGE_PID" "$TS_PID"; do
        if [ -n "$PID" ]; then
            kill -TERM "$PID" 2>/dev/null || true
        fi
    done

    for PID in "$TOMCAT_PID" "$BRIDGE_LOG_PID" "$BRIDGE_PID" "$TS_PID"; do
        if [ -n "$PID" ]; then
            wait "$PID" 2>/dev/null || true
        fi
    done

    echo "Render services stopped."
}

trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# ============================================================
# VERIFY REQUIRED FILES
# ============================================================

if [ ! -f "$BRIDGE_SCRIPT" ]; then
    echo "ERROR: MySQL bridge script not found: $BRIDGE_SCRIPT"
    exit 1
fi

mkdir -p "$TS_DIR"

# ============================================================
# START TAILSCALE
# ============================================================

echo "Starting Tailscale daemon..."

tailscaled \
    --tun=userspace-networking \
    --socks5-server=127.0.0.1:1055 \
    --socket="$TS_SOCKET" \
    --state="$TS_STATE" \
    > "$TS_LOG" 2>&1 &

TS_PID=$!

# ============================================================
# WAIT FOR TAILSCALE SOCKET
# ============================================================

echo "Waiting for Tailscale socket..."

READY=0
i=0

while [ "$i" -lt 30 ]; do

    if [ -S "$TS_SOCKET" ]; then
        READY=1
        break
    fi

    if ! kill -0 "$TS_PID" 2>/dev/null; then
        echo "ERROR: Tailscale daemon stopped."
        tail -n 50 "$TS_LOG"
        exit 1
    fi

    i=$((i + 1))
    sleep 1
done

if [ "$READY" -ne 1 ]; then
    echo "ERROR: Tailscale socket not ready."
    tail -n 50 "$TS_LOG"
    exit 1
fi

echo "Tailscale socket ready."

# ============================================================
# AUTHENTICATE TAILSCALE
# ============================================================

echo "Authenticating Tailscale..."

if ! tailscale --socket="$TS_SOCKET" up \
    --auth-key="$TS_AUTHKEY" \
    --hostname=render-ims \
    --accept-routes=false \
    --timeout=60s; then

    echo "ERROR: Tailscale authentication failed."
    tail -n 50 "$TS_LOG"
    exit 1
fi

echo "Tailscale authentication successful."

# ============================================================
# VERIFY TAILSCALE STATUS
# ============================================================

echo "Tailscale IPv4 address:"
tailscale --socket="$TS_SOCKET" ip -4

echo "Tailscale peers:"
tailscale --socket="$TS_SOCKET" status

# ============================================================
# START MYSQL BRIDGE
# ============================================================

echo "Starting MySQL TCP bridge..."

: > "$BRIDGE_LOG"

python3 -u "$BRIDGE_SCRIPT" \
    > "$BRIDGE_LOG" 2>&1 &

BRIDGE_PID=$!

# ============================================================
# WAIT FOR MYSQL BRIDGE
# ============================================================

echo "Waiting for MySQL bridge..."

READY=0
i=0

while [ "$i" -lt 30 ]; do

    # Support both known startup messages from the bridge.
    if grep -Eq \
        "MySQL bridge ready\.|MySQL bridge listening on 127\.0\.0\.1:13306" \
        "$BRIDGE_LOG" 2>/dev/null; then

        READY=1
        break
    fi

    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
        echo "ERROR: MySQL bridge exited."
        cat "$BRIDGE_LOG"
        exit 1
    fi

    i=$((i + 1))
    sleep 1
done

if [ "$READY" -ne 1 ]; then
    echo "ERROR: MySQL bridge did not report readiness."
    cat "$BRIDGE_LOG"
    exit 1
fi

echo "MySQL bridge started successfully."

# ============================================================
# STREAM BRIDGE LOGS
# ============================================================

tail -n +1 -f "$BRIDGE_LOG" &
BRIDGE_LOG_PID=$!

# ============================================================
# START TOMCAT
# ============================================================

echo "Starting Tomcat 9..."

catalina.sh run &

TOMCAT_PID=$!

echo "Tomcat process started: $TOMCAT_PID"

# ============================================================
# MONITOR PROCESSES
# ============================================================

echo "Monitoring Tomcat, MySQL bridge and Tailscale..."

while true; do

    if ! kill -0 "$TOMCAT_PID" 2>/dev/null; then
        echo "ERROR: Tomcat stopped."
        exit 1
    fi

    if ! kill -0 "$BRIDGE_PID" 2>/dev/null; then
        echo "ERROR: MySQL bridge stopped."
        tail -n 50 "$BRIDGE_LOG"
        exit 1
    fi

    if ! kill -0 "$TS_PID" 2>/dev/null; then
        echo "ERROR: Tailscale daemon stopped."
        tail -n 50 "$TS_LOG"
        exit 1
    fi

    sleep 5
done
