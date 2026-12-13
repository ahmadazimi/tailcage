#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${REPO_ROOT}/.env"
TLS_CERT_DIR="${TLS_CERT_DIR:-${REPO_ROOT}/.certs}"
case "$TLS_CERT_DIR" in
  -*) TLS_CERT_DIR="./${TLS_CERT_DIR}" ;;
esac
TLS_CERT_FILE="${TLS_CERT_DIR}/cert.pem"

TS_CONTAINER="sandbox-tailscale"
CHROME_CONTAINER="sandbox-chromium"
TS_SOCKET="/run/tailscale/tailscaled.sock"

PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

# Safely extract specific non-secret config keys from .env without sourcing/executing
# arbitrary shell metacharacters (e.g., '$', '`', '!', spaces) in passwords.
read_env_var() {
  local key="$1"
  local file="${2:-$ENV_FILE}"
  if [ ! -f "$file" ]; then
    return 0
  fi
  awk -v k="$key" '
    BEGIN { sq = sprintf("%c", 39) }
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
      line = $0
      sub(/^[[:space:]]*export[[:space:]]+/, "", line)
      eq = index(line, "=")
      if (eq == 0) next
      name = substr(line, 1, eq - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", name)
      if (name != k) next
      val = substr(line, eq + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", val)
      if (substr(val, 1, 1) == "\"") {
        sub(/^"/, "", val)
        sub(/"([[:space:]]+#.*)?$/, "", val)
      } else if (substr(val, 1, 1) == sq) {
        sub("^" sq, "", val)
        sub(sq "([[:space:]]+#.*)?$", "", val)
      } else {
        sub(/[[:space:]]+#.*$/, "", val)
        gsub(/[[:space:]]+$/, "", val)
      }
      result = val
    }
    END { if (result != "") printf "%s", result }
  ' "$file"
}

EXPECTED_EXIT_IP="${EXPECTED_EXIT_IP:-$(read_env_var EXPECTED_EXIT_IP)}"
TS_ACCEPT_ROUTES="${TS_ACCEPT_ROUTES:-$(read_env_var TS_ACCEPT_ROUTES)}"
TS_TAG_ARGS="${TS_TAG_ARGS:-$(read_env_var TS_TAG_ARGS)}"
BROWSER_HTTPS_PORT="${BROWSER_HTTPS_PORT:-$(read_env_var BROWSER_HTTPS_PORT)}"
BROWSER_HTTPS_PORT="${BROWSER_HTTPS_PORT:-3001}"
case "$BROWSER_HTTPS_PORT" in
  ''|*[!0-9]*)
    BROWSER_HTTPS_PORT="3001"
    ;;
  *)
    if [ "$BROWSER_HTTPS_PORT" -lt 1 ] || [ "$BROWSER_HTTPS_PORT" -gt 65535 ]; then
      BROWSER_HTTPS_PORT="3001"
    fi
    ;;
esac

run_with_timeout() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  elif command -v perl >/dev/null 2>&1; then
    perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
  else
    "$@"
  fi
}

pass() {
  printf "\033[32m[PASS]\033[0m %s\n" "$1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  printf "\033[31m[FAIL]\033[0m %s\n" "$1"
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

warn() {
  printf "\033[33m[WARN]\033[0m %s\n" "$1"
  WARN_COUNT=$((WARN_COUNT + 1))
}

section() {
  printf "\n\033[1m=== %s ===\033[0m\n" "$1"
}

# Pre-flight: ensure both containers are running and curl exists inside Chromium container
for c in "$TS_CONTAINER" "$CHROME_CONTAINER"; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo false)" != "true" ]; then
    fail "Container '$c' is not running. Start the stack first with: make up"
    exit 1
  fi
done

if ! docker exec "$CHROME_CONTAINER" sh -c 'command -v curl >/dev/null 2>&1'; then
  fail "'curl' is missing inside $CHROME_CONTAINER; cannot run network egress and isolation probes"
  exit 1
fi

# Probe whether a TCP handshake succeeds from inside $CHROME_CONTAINER.
# Outputs: "connected", "blocked", or "error" (never silently false-passes on missing binaries).
probe_tcp_from_browser() {
  local target_ip="$1"
  local target_port="$2"
  local url="http://${target_ip}:${target_port}"
  local connects=""

  case "$target_ip" in
    *:*) url="http://[${target_ip}]:${target_port}" ;;
  esac

  connects="$(docker exec "$CHROME_CONTAINER" curl -s -o /dev/null --connect-timeout 2 --max-time 3 -w '%{num_connects}' "$url" 2>/dev/null || true)"
  case "$connects" in
    0)
      printf "blocked"
      ;;
    [1-9]*)
      printf "connected"
      ;;
    *)
      printf "error"
      ;;
  esac
}

# -----------------------------------------------------------------------------
# 1. Container Hardening & Host Isolation Checks
# -----------------------------------------------------------------------------
section "1. Container Isolation & Port Binding Hygiene"

CHROME_MOUNTS="$(docker inspect -f '{{range .Mounts}}{{.Type}} {{end}}' "$CHROME_CONTAINER" 2>/dev/null || true)"
if echo "$CHROME_MOUNTS" | grep -qw "bind"; then
  fail "Host bind mount detected on $CHROME_CONTAINER ($CHROME_MOUNTS)"
else
  pass "Zero host filesystem bind mounts on $CHROME_CONTAINER (mounts: ${CHROME_MOUNTS:-none})"
fi

PORT_BINDINGS="$(docker port "$TS_CONTAINER" 2>/dev/null || true)"
if [ -z "$PORT_BINDINGS" ]; then
  warn "No published ports reported on $TS_CONTAINER"
elif echo "$PORT_BINDINGS" | grep -qE '0\.0\.0\.0|::'; then
  fail "Wildcard port binding detected on $TS_CONTAINER: $PORT_BINDINGS"
else
  pass "All published ports are strictly bound to 127.0.0.1"
fi

if command -v openssl >/dev/null 2>&1; then
  SERVED_CERT_PEM="$(run_with_timeout 3 openssl s_client -connect "127.0.0.1:${BROWSER_HTTPS_PORT}" -servername localhost </dev/null 2>/dev/null \
    | openssl x509 2>/dev/null || true)"
  SERVED_TLS_FP=""
  if [ -n "$SERVED_CERT_PEM" ]; then
    SERVED_TLS_FP="$(printf '%s\n' "$SERVED_CERT_PEM" | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
  fi
  if [ -z "$SERVED_TLS_FP" ]; then
    warn "Could not inspect TLS certificate on 127.0.0.1:${BROWSER_HTTPS_PORT} (Selkies may still be starting)"
  elif [ -f "$TLS_CERT_FILE" ]; then
    EXPECTED_TLS_FP="$(openssl x509 -in "$TLS_CERT_FILE" -noout -fingerprint -sha256 2>/dev/null || true)"
    if [ -n "$EXPECTED_TLS_FP" ] && [ "$SERVED_TLS_FP" = "$EXPECTED_TLS_FP" ]; then
      if ! openssl x509 -in "$TLS_CERT_FILE" -noout -checkend 0 >/dev/null 2>&1; then
        warn "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) serves an EXPIRED certificate from ${TLS_CERT_FILE} (re-run 'make tls-setup')"
      else
        MKCERT_CAROOT=""
        if command -v mkcert >/dev/null 2>&1; then
          MKCERT_CAROOT="$(mkcert -CAROOT 2>/dev/null || true)"
        fi
        if [ -n "$MKCERT_CAROOT" ] && [ -r "${MKCERT_CAROOT}/rootCA.pem" ] \
          && ! openssl verify -CAfile "${MKCERT_CAROOT}/rootCA.pem" "$TLS_CERT_FILE" >/dev/null 2>&1; then
          warn "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) serves ${TLS_CERT_FILE}, which is not signed by current mkcert rootCA.pem (re-run 'make tls-setup')"
        else
          pass "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) serves valid locally-trusted certificate from ${TLS_CERT_FILE}"
        fi
      fi
    else
      warn "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) does not match ${TLS_CERT_FILE} (run 'bash ./scripts/tls.sh inject')"
    fi
  else
    SERVED_ISSUER="$(printf '%s\n' "$SERVED_CERT_PEM" | openssl x509 -noout -issuer 2>/dev/null || true)"
    if printf '%s' "$SERVED_ISSUER" | grep -qi 'mkcert'; then
      warn "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) still serves an in-volume mkcert certificate while ${TLS_CERT_FILE} is absent (run 'make down' to reset)"
    else
      warn "HTTPS UI (127.0.0.1:${BROWSER_HTTPS_PORT}) uses ephemeral self-signed TLS (run 'make tls-setup' for trusted HTTPS)"
    fi
  fi
fi

# -----------------------------------------------------------------------------
# 2. Tailscale Status, Exit Node & Policy Preferences
# -----------------------------------------------------------------------------
section "2. Tailscale Exit Node & Hardened Preferences"

TS_STATUS_JSON="$(docker exec "$TS_CONTAINER" tailscale --socket="$TS_SOCKET" status --json 2>/dev/null || true)"
if [ -z "$TS_STATUS_JSON" ]; then
  fail "Unable to query Tailscale status inside $TS_CONTAINER"
else
  if echo "$TS_STATUS_JSON" | grep -qE '"BackendState":[[:space:]]*"Running"'; then
    pass "Tailscale BackendState is Running"
  else
    fail "Tailscale BackendState is NOT Running"
  fi

  EXIT_ONLINE="$(echo "$TS_STATUS_JSON" | awk '
    /"ExitNodeStatus":[[:space:]]*\{/ { e=1 }
    e && /"Online":[[:space:]]*true/ { o=1 }
    e && /^[[:space:]]*\}/ { e=0 }
    END { print (o ? "true" : "false") }
  ')"
  EXIT_NODE_IP="$(echo "$TS_STATUS_JSON" | awk '
    /"ExitNodeStatus":[[:space:]]*\{/ { e=1 }
    e && /"100\.[0-9]+\.[0-9]+\.[0-9]+/ {
      sub(/\/.*/, "", $0); gsub(/[^0-9.]/, "", $0); print $0; exit
    }
    e && /^[[:space:]]*\}/ { e=0 }
  ')"

  if [ "$EXIT_ONLINE" = "true" ]; then
    pass "Tailscale Exit Node is active and online (Tailnet IP: ${EXIT_NODE_IP:-unknown})"
  else
    fail "Tailscale Exit Node is NOT active or offline"
  fi

  if echo "$TS_TAG_ARGS" | grep -q 'tag:sandbox'; then
    if echo "$TS_STATUS_JSON" | grep -q '"tag:sandbox"'; then
      pass "Node carries enforced ACL tag: tag:sandbox"
    else
      fail "Node does NOT carry tag:sandbox (check TS_AUTHKEY and Tailscale policy tagOwners)"
    fi
  else
    pass "Shared-Exit-Node mode active (ephemeral user-owned node; protected by --shields-up + CGNAT/ULA egress block)"
  fi

  # Verify container-level Tailnet lateral-movement firewall on tailscale0 (IPv4 & IPv6)
  TS_IPTABLES="$(docker exec "$TS_CONTAINER" iptables -S OUTPUT 2>/dev/null || true)"
  if echo "$TS_IPTABLES" | grep -qE -- '(-d 100\.64\.0\.0/10.*-o tailscale0|-o tailscale0.*-d 100\.64\.0\.0/10).*-j REJECT'; then
    pass "IPv4 Tailnet lateral-movement firewall active (100.64.0.0/10 REJECT on tailscale0)"
  else
    fail "IPv4 Tailnet lateral-movement firewall rule missing on tailscale0"
  fi

  if docker exec "$TS_CONTAINER" test -f /proc/net/if_inet6 2>/dev/null; then
    TS_IP6TABLES="$(docker exec "$TS_CONTAINER" ip6tables -S OUTPUT 2>/dev/null || true)"
    if echo "$TS_IP6TABLES" | grep -qiE -- '(-d fd7a:115c:a1e0::/48.*-o tailscale0|-o tailscale0.*-d fd7a:115c:a1e0::/48).*-j REJECT'; then
      pass "IPv6 Tailnet lateral-movement firewall active (fd7a:115c:a1e0::/48 REJECT on tailscale0)"
    else
      fail "IPv6 Tailnet lateral-movement firewall rule missing on tailscale0"
    fi
  fi
fi

TS_PREFS_JSON="$(docker exec "$TS_CONTAINER" tailscale --socket="$TS_SOCKET" debug prefs 2>/dev/null || true)"
if [ -z "$TS_PREFS_JSON" ]; then
  warn "Unable to inspect 'tailscale debug prefs'"
else
  if echo "$TS_PREFS_JSON" | grep -qE '"ExitNodeAllowLANAccess":[[:space:]]*false'; then
    pass "ExitNodeAllowLANAccess is strictly disabled (false)"
  else
    fail "ExitNodeAllowLANAccess is NOT false"
  fi

  if echo "$TS_PREFS_JSON" | grep -qE '"CorpDNS":[[:space:]]*true'; then
    pass "Tailscale DNS acceptance (CorpDNS / --accept-dns) is enabled (true)"
  else
    fail "Tailscale DNS acceptance (CorpDNS) is NOT true"
  fi

  if echo "$TS_PREFS_JSON" | grep -qE '"ShieldsUp":[[:space:]]*true'; then
    pass "Tailscale ShieldsUp (--shields-up) is enabled (blocks all inbound Tailnet connections)"
  else
    fail "Tailscale ShieldsUp (--shields-up) is NOT true"
  fi

  if [ "${TS_ACCEPT_ROUTES:-false}" = "false" ]; then
    if echo "$TS_PREFS_JSON" | grep -qE '"RouteAll":[[:space:]]*false'; then
      pass "Subnet route acceptance (--accept-routes) is disabled (false)"
    else
      fail "Subnet route acceptance (RouteAll) is NOT false"
    fi
  else
    warn "TS_ACCEPT_ROUTES is set to '${TS_ACCEPT_ROUTES}' in .env (non-default)"
  fi
fi

# -----------------------------------------------------------------------------
# 3. Public Exit IP Verification (from inside Chromium container)
# -----------------------------------------------------------------------------
section "3. Public Egress IP Verification"

fetch_public_ip() {
  local runner="$1"
  local ip=""
  local url=""
  for url in https://ifconfig.me https://icanhazip.com https://ident.me https://checkip.amazonaws.com; do
    if [ "$runner" = "container" ]; then
      ip="$(docker exec "$CHROME_CONTAINER" curl -4 -fsS --max-time 8 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    else
      ip="$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if echo "$ip" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
      printf "%s" "$ip"
      return 0
    fi
  done
  return 1
}

SANDBOX_IP="$(fetch_public_ip container || true)"
if [ -z "$SANDBOX_IP" ]; then
  fail "Could not fetch public IP from inside $CHROME_CONTAINER (internet egress failed)"
else
  pass "Sandbox public exit IP: $SANDBOX_IP"

  if [ -n "$EXPECTED_EXIT_IP" ]; then
    if [ "$SANDBOX_IP" = "$EXPECTED_EXIT_IP" ]; then
      pass "Sandbox exit IP matches EXPECTED_EXIT_IP ($EXPECTED_EXIT_IP)"
    else
      fail "Sandbox exit IP ($SANDBOX_IP) does NOT match EXPECTED_EXIT_IP ($EXPECTED_EXIT_IP)"
    fi
  fi

  HOST_IP="$(fetch_public_ip host || true)"
  if [ -n "$HOST_IP" ]; then
    if [ "$SANDBOX_IP" != "$HOST_IP" ]; then
      pass "Sandbox exit IP ($SANDBOX_IP) differs from local host IP ($HOST_IP)"
    else
      warn "Sandbox exit IP ($SANDBOX_IP) matches local host IP ($HOST_IP) — expected only if your Exit Node shares this WAN IP"
    fi
  else
    warn "Could not fetch local host IP for comparison (confirm $SANDBOX_IP matches your Exit Node manually)"
  fi
fi

# -----------------------------------------------------------------------------
# 4. DNS Leak Prevention Verification
# -----------------------------------------------------------------------------
section "4. DNS Resolution & Leak Check"

RESOLV_CONF="$(docker exec "$CHROME_CONTAINER" cat /etc/resolv.conf 2>/dev/null || true)"
NAMESERVERS="$(echo "$RESOLV_CONF" | awk '/^[[:space:]]*nameserver[[:space:]]+/ {print $2}')"

if echo "$NAMESERVERS" | grep -qx '100\.100\.100\.100'; then
  pass "Chromium /etc/resolv.conf uses Tailscale MagicDNS (100.100.100.100)"
else
  fail "Chromium /etc/resolv.conf does NOT point to 100.100.100.100 (found: ${NAMESERVERS:-none})"
fi

LEAKY_NS="$(echo "$NAMESERVERS" | grep -E '^(127\.0\.0\.11|10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.)' || true)"
if [ -n "$LEAKY_NS" ]; then
  fail "Local/Docker nameserver present in Chromium /etc/resolv.conf: $LEAKY_NS"
else
  pass "No Docker (127.0.0.11) or private RFC1918 host nameservers in /etc/resolv.conf"
fi

if docker exec "$CHROME_CONTAINER" getent hosts cloudflare.com >/dev/null 2>&1; then
  pass "Live DNS resolution through Tailscale tunnel succeeded (cloudflare.com)"
else
  fail "Live DNS resolution failed inside $CHROME_CONTAINER"
fi

# -----------------------------------------------------------------------------
# 5. Host & Local LAN Unreachability Checks
# -----------------------------------------------------------------------------
section "5. Host & Local LAN Isolation Checks"

# 5a. host.docker.internal must be unreachable
HOST_INTERNAL_RES="$(probe_tcp_from_browser host.docker.internal 80)"
if [ "$HOST_INTERNAL_RES" = "connected" ]; then
  fail "host.docker.internal was reachable from $CHROME_CONTAINER!"
elif [ "$HOST_INTERNAL_RES" = "error" ]; then
  fail "Unable to execute host.docker.internal probe inside $CHROME_CONTAINER"
else
  pass "host.docker.internal is unreachable from $CHROME_CONTAINER"
fi

# 5b. Verify kernel routing table sends host LAN traffic to tailscale0 (never eth0)
#     and verify host LAN gateway is unreachable from Chromium (macOS & Linux compatible)
HOST_LAN_GW=""
if command -v route >/dev/null 2>&1; then
  HOST_LAN_GW="$(route -n get default 2>/dev/null | awk '/gateway:/ {print $2; exit}' || true)"
fi
if [ -z "$HOST_LAN_GW" ] && command -v ip >/dev/null 2>&1; then
  HOST_LAN_GW="$(ip route show default 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
fi

if [ -n "$HOST_LAN_GW" ]; then
  LAN_ROUTE_DEV="$(docker exec "$TS_CONTAINER" ip route get "$HOST_LAN_GW" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
  if [ "$LAN_ROUTE_DEV" = "eth0" ]; then
    fail "Host LAN gateway ($HOST_LAN_GW) routes directly via eth0 instead of tailscale0!"
  else
    pass "Host LAN gateway ($HOST_LAN_GW) does NOT route via eth0 (route dev: ${LAN_ROUTE_DEV:-blocked})"
  fi

  LAN_REACHABLE=0
  for port in 80 443 53; do
    PROBE_STATE="$(probe_tcp_from_browser "$HOST_LAN_GW" "$port")"
    if [ "$PROBE_STATE" = "connected" ]; then
      LAN_REACHABLE=1
      fail "Host LAN gateway ${HOST_LAN_GW}:${port} was reachable from $CHROME_CONTAINER!"
    elif [ "$PROBE_STATE" = "error" ]; then
      LAN_REACHABLE=1
      fail "Failed executing TCP isolation probe to ${HOST_LAN_GW}:${port} from $CHROME_CONTAINER"
    fi
  done
  if [ "$LAN_REACHABLE" -eq 0 ]; then
    pass "Host LAN gateway ($HOST_LAN_GW) is unreachable from $CHROME_CONTAINER"
  fi
else
  warn "Could not auto-detect host LAN gateway; skipping gateway probe"
fi

# 5c. Docker bridge gateway must NOT route arbitrary outbound connections via eth0
DOCKER_GW="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$TS_CONTAINER" 2>/dev/null | awk '{print $1}' || true)"
if [ -z "$DOCKER_GW" ]; then
  DOCKER_GW="$(docker exec "$TS_CONTAINER" ip route show default 2>/dev/null | awk '/default/ {print $3; exit}' || true)"
fi

if [ -n "$DOCKER_GW" ]; then
  GW_ROUTE_DEV="$(docker exec "$TS_CONTAINER" ip route get "$DOCKER_GW" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
  if [ "$GW_ROUTE_DEV" = "eth0" ]; then
    fail "Outbound traffic to Docker bridge gateway ($DOCKER_GW) routes via eth0!"
  else
    pass "Outbound traffic to Docker bridge gateway ($DOCKER_GW) is isolated from eth0 (route dev: ${GW_ROUTE_DEV:-blocked})"
  fi

  GW_REACHABLE=0
  for port in 22 80; do
    GW_PROBE="$(probe_tcp_from_browser "$DOCKER_GW" "$port")"
    if [ "$GW_PROBE" = "connected" ]; then
      GW_REACHABLE=1
      fail "Docker bridge gateway (${DOCKER_GW}:${port}) accepted outbound connection from $CHROME_CONTAINER!"
    elif [ "$GW_PROBE" = "error" ]; then
      GW_REACHABLE=1
      fail "Failed executing TCP isolation probe to Docker bridge gateway (${DOCKER_GW}:${port})"
    fi
  done
  if [ "$GW_REACHABLE" -eq 0 ]; then
    pass "Docker bridge gateway ($DOCKER_GW) blocks outbound probes from $CHROME_CONTAINER"
  fi
fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
printf "\n\033[1m=== Verification Summary ===\033[0m\n"
printf "Passed: %d | Warnings: %d | Failed: %d\n" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"

if [ "$FAIL_COUNT" -gt 0 ]; then
  printf "\033[31mSecurity verification FAILED. Inspect the failures above before browsing.\033[0m\n"
  exit 1
fi

printf "\033[32mAll security & network isolation checks PASSED.\033[0m\n"
