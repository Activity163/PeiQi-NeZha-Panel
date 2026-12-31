#!/usr/bin/env bash
# Cross-repository lean Panel + Agent smoke test.
# Local-only: builds both binaries, binds 127.0.0.1 on an ephemeral port,
# uses fake credentials, and never pushes images or contacts production.
set -euo pipefail

if [[ -z "${NEZHA_PANEL_DIR:-}" ]]; then
  printf 'E2E smoke: NEZHA_PANEL_DIR must point to the Panel source root\n' >&2
  exit 1
fi
if [[ -z "${NEZHA_AGENT_DIR:-}" ]]; then
  printf 'E2E smoke: NEZHA_AGENT_DIR must point to the Agent source root\n' >&2
  exit 1
fi
[[ -d "$NEZHA_PANEL_DIR" ]] || { printf 'E2E smoke: NEZHA_PANEL_DIR is not a directory: %s\n' "$NEZHA_PANEL_DIR" >&2; exit 1; }
[[ -d "$NEZHA_AGENT_DIR" ]] || { printf 'E2E smoke: NEZHA_AGENT_DIR is not a directory: %s\n' "$NEZHA_AGENT_DIR" >&2; exit 1; }
NEZHA_PANEL_DIR=$(cd "$NEZHA_PANEL_DIR" && pwd -P)
NEZHA_AGENT_DIR=$(cd "$NEZHA_AGENT_DIR" && pwd -P)
for tool in go curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { printf 'E2E smoke: required tool not found: %s\n' "$tool" >&2; exit 1; }
done

WORK=""
PANEL_PID=""
AGENT_PID=""

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if (( rc != 0 )); then
    printf '\n===== E2E smoke failed (exit %d); diagnostic log tails =====\n' "$rc" >&2
    if [[ -n "$WORK" && -d "$WORK" ]]; then
      local name
      for name in build-panel.log build-agent.log panel.log agent.log; do
        if [[ -s "$WORK/$name" ]]; then
          printf '\n----- %s (last 80 lines) -----\n' "$name" >&2
          tail -n 80 -- "$WORK/$name" >&2 || true
        fi
      done
    fi
  fi

  local pid
  # Stop the Agent first, then the Panel. Never leave a process pointing at a
  # deleted temporary directory.
  for pid in "$AGENT_PID" "$PANEL_PID"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  for pid in "$AGENT_PID" "$PANEL_PID"; do
    if [[ -n "$pid" ]]; then
      local attempt
      for attempt in $(seq 1 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -KILL "$pid" 2>/dev/null || true
      fi
      wait "$pid" 2>/dev/null || true
    fi
  done
  if [[ -n "$WORK" && -d "$WORK" ]]; then
    rm -rf -- "$WORK" || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
  printf 'E2E smoke: %s\n' "$*" >&2
  exit 1
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/nezha-lean-e2e.XXXXXX")
mkdir -p "$WORK/data" "$WORK/agent"

# Fake, ephemeral credentials only. None of these is a production secret.
TEST_AGENT_SECRET="0123456789abcdef0123456789abcdef"
TEST_JWT_SECRET="e2e-smoke-only-fake-jwt-key-0123456789abcdef0123456789abcdef-not-for-production"
TEST_UUID="11111111-2222-4333-8444-555555555555"

PANEL_PORT=$(python3 - <<'PY'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
PY
)
[[ "$PANEL_PORT" =~ ^[0-9]+$ ]] || fail "could not allocate a local port"
BASE_URL="http://127.0.0.1:${PANEL_PORT}"
REAL_IP_HEADER="nz-realip: 127.0.0.1"

printf 'E2E smoke: building Panel and Agent binaries...\n'
if ! (cd "$NEZHA_PANEL_DIR" && CGO_ENABLED=1 go build -tags go_json -o "$WORK/dashboard" ./cmd/dashboard) >"$WORK/build-panel.log" 2>&1; then
  fail "Panel build failed"
fi
if ! (cd "$NEZHA_AGENT_DIR" && CGO_ENABLED=0 go build -o "$WORK/nezha-agent" ./cmd/agent) >"$WORK/build-agent.log" 2>&1; then
  fail "Agent build failed"
fi

cat >"$WORK/data/config.yaml" <<EOF
listen_host: "127.0.0.1"
listen_port: ${PANEL_PORT}
location: "Asia/Shanghai"
language: "zh_CN"
site_name: "Lean E2E Smoke"
agent_secret_key: "${TEST_AGENT_SECRET}"
jwt_secret_key: "${TEST_JWT_SECRET}"
agent_real_ip_header: ""
web_real_ip_header: "nz-realip"
tls: false
force_auth: false
debug: false
EOF

cat >"$WORK/agent/config.yml" <<EOF
server: "127.0.0.1:${PANEL_PORT}"
client_secret: "${TEST_AGENT_SECRET}"
uuid: "${TEST_UUID}"
tls: false
insecure_tls: true
disable_auto_update: true
disable_force_update: true
disable_nat: true
disable_command_execute: true
disable_send_query: true
debug: false
report_delay: 1
EOF
chmod 600 "$WORK/data/config.yaml" "$WORK/agent/config.yml"

# Explicit -c/-db and a private working directory keep all state inside $WORK.
(
  cd "$WORK/data"
  exec "$WORK/dashboard" -c "$WORK/data/config.yaml" -db "$WORK/data/sqlite.db"
) >"$WORK/panel.log" 2>&1 &
PANEL_PID=$!

json_is_success() {
  python3 -c 'import json, sys
try:
    value = json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(value, dict) and value.get("success") is True else 1)'
}

panel_ready=0
deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
  kill -0 "$PANEL_PID" 2>/dev/null || fail "Panel exited before becoming ready"
  if body=$(curl -fsS --max-time 2 -H "$REAL_IP_HEADER" "$BASE_URL/api/v1/setting" 2>/dev/null) && printf '%s' "$body" | json_is_success; then
    panel_ready=1
    break
  fi
  sleep 1
done
unset body
(( panel_ready == 1 )) || fail "Panel /api/v1/setting was not ready within 60s"

# Fresh DB bootstrap creates admin/admin. The response token stays in memory
# and is never printed. The Origin names the same loopback authority as Host.
LOGIN_TOKEN=""
for attempt in $(seq 1 10); do
  if login_response=$(curl -sS --max-time 5 \
    -H "$REAL_IP_HEADER" \
    -H "Content-Type: application/json" \
    -H "Origin: $BASE_URL" \
    --data-binary '{"username":"admin","password":"admin"}' \
    "$BASE_URL/api/v1/login" 2>/dev/null); then
    if LOGIN_TOKEN=$(printf '%s' "$login_response" | python3 -c 'import json, sys
try:
    value = json.load(sys.stdin)
except Exception:
    print("E2E smoke: login returned non-JSON", file=sys.stderr)
    sys.exit(1)
if not isinstance(value, dict) or value.get("success") is not True:
    error = value.get("error", "unknown error") if isinstance(value, dict) else "invalid response"
    print("E2E smoke: admin login rejected: " + str(error), file=sys.stderr)
    sys.exit(1)
token = (value.get("data") or {}).get("token")
if not isinstance(token, str) or not token:
    print("E2E smoke: login response has no data.token", file=sys.stderr)
    sys.exit(1)
print(token)'); then
      unset login_response
      break
    fi
    LOGIN_TOKEN=""
  fi
  unset login_response
  sleep 1
done
[[ -n "$LOGIN_TOKEN" ]] || fail "admin login failed"
kill -0 "$PANEL_PID" 2>/dev/null || fail "Panel exited after login"

(
  cd "$WORK/agent"
  exec "$WORK/nezha-agent" -c "$WORK/agent/config.yml"
) >"$WORK/agent.log" 2>&1 &
AGENT_PID=$!

# Wait for the Agent's gRPC registration and first state report, observed
# through the authenticated server inventory.
SERVER_SUMMARY=""
deadline=$((SECONDS + 60))
while (( SECONDS < deadline )); do
  kill -0 "$PANEL_PID" 2>/dev/null || fail "Panel exited while waiting for Agent registration"
  kill -0 "$AGENT_PID" 2>/dev/null || fail "Agent exited before registering"
  if inventory=$(curl -sS --max-time 3 \
    -H "$REAL_IP_HEADER" \
    -H "Authorization: Bearer $LOGIN_TOKEN" \
    "$BASE_URL/api/v1/server" 2>/dev/null); then
    if SERVER_SUMMARY=$(printf '%s' "$inventory" | python3 -c 'import json, sys
uuid = sys.argv[1]
try:
    value = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(value, dict) or value.get("success") is not True:
    sys.exit(1)
for server in value.get("data") or []:
    if server.get("uuid") != uuid:
        continue
    state = server.get("state")
    last_active = server.get("last_active") or ""
    reported_state = isinstance(state, dict) and len(state) > 0
    active = isinstance(last_active, str) and bool(last_active) and not last_active.startswith("0001-01-01")
    if reported_state or active:
        fields = len(state) if isinstance(state, dict) else 0
        print("{}|{}|{}|{}".format(server.get("id"), uuid, fields, last_active))
        sys.exit(0)
sys.exit(1)' "$TEST_UUID"); then
      unset inventory
      break
    fi
    SERVER_SUMMARY=""
  fi
  unset inventory
  sleep 1
done
[[ -n "$SERVER_SUMMARY" ]] || fail "Agent $TEST_UUID did not register and report state within 60s"
IFS='|' read -r SERVER_ID SERVER_UUID STATE_FIELDS LAST_ACTIVE <<<"$SERVER_SUMMARY"

kill -0 "$PANEL_PID" 2>/dev/null || fail "Panel is no longer running"
kill -0 "$AGENT_PID" 2>/dev/null || fail "Agent is no longer running"

assert_removed_route_404() {
  local method="$1" path="$2" code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 \
    -X "$method" \
    -H "$REAL_IP_HEADER" \
    -H "Authorization: Bearer $LOGIN_TOKEN" \
    -H "Content-Type: application/json" \
    "$BASE_URL$path") || fail "request failed while checking removed route $method $path"
  [[ "$code" == "404" ]] || fail "removed route $method $path returned HTTP $code, want 404"
  printf '  removed route: %-4s %-18s -> HTTP 404\n' "$method" "$path"
}

printf 'E2E smoke: checking retired routes...\n'
assert_removed_route_404 GET /api/v1/ddns
assert_removed_route_404 GET /api/v1/nat
assert_removed_route_404 GET /api/v1/user
assert_removed_route_404 GET /api/v1/api-tokens
assert_removed_route_404 POST /mcp

kill -0 "$PANEL_PID" 2>/dev/null || fail "Panel is no longer running after route checks"
kill -0 "$AGENT_PID" 2>/dev/null || fail "Agent is no longer running after route checks"

printf '\nE2E SMOKE PASS\n'
printf '  panel: pid=%s url=%s ready=true\n' "$PANEL_PID" "$BASE_URL"
printf '  agent: pid=%s uuid=%s registered=true\n' "$AGENT_PID" "$SERVER_UUID"
printf '  server: id=%s online=true state_fields=%s last_active=%s\n' "$SERVER_ID" "$STATE_FIELDS" "$LAST_ACTIVE"
printf '  removed routes: GET /api/v1/ddns, GET /api/v1/nat, GET /api/v1/user, GET /api/v1/api-tokens, POST /mcp => 404\n'
