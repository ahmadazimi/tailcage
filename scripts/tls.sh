#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CHROME_CONTAINER="sandbox-chromium"
CERT_DIR="${TLS_CERT_DIR:-${REPO_ROOT}/.certs}"
case "$CERT_DIR" in
  -*) CERT_DIR="./${CERT_DIR}" ;;
esac
CERT_FILE="${CERT_DIR}/cert.pem"
KEY_FILE="${CERT_DIR}/cert.key"
ENV_FILE="${REPO_ROOT}/.env"

info() {
  printf "\033[36m[TLS]\033[0m %s\n" "$1"
}

ok() {
  printf "\033[32m[TLS]\033[0m %s\n" "$1"
}

warn() {
  printf "\033[33m[TLS]\033[0m %s\n" "$1"
}

err() {
  printf "\033[31m[TLS]\033[0m %s\n" "$1" >&2
}

# Safely extract specific non-secret config keys from .env without sourcing/executing
# arbitrary shell metacharacters, supporting optional 'export ' prefixes and quotes.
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

read_https_port() {
  local port="${BROWSER_HTTPS_PORT:-}"
  if [ -z "$port" ]; then
    port="$(read_env_var BROWSER_HTTPS_PORT)"
  fi
  port="${port:-3001}"
  case "$port" in
    ''|*[!0-9]*)
      warn "Invalid BROWSER_HTTPS_PORT '${port}'; falling back to 3001."
      port="3001"
      ;;
    *)
      if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        warn "Out-of-range BROWSER_HTTPS_PORT '${port}'; falling back to 3001."
        port="3001"
      fi
      ;;
  esac
  printf "%s" "$port"
}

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

is_chromium_running() {
  local state
  state="$(docker inspect -f '{{.State.Running}}' "$CHROME_CONTAINER" 2>/dev/null || echo false)"
  [ "$state" = "true" ]
}

validate_local_cert_pair() {
  if ! command -v openssl >/dev/null 2>&1; then
    return 0
  fi

  local cert_pub
  local key_pub
  cert_pub="$(openssl x509 -noout -pubkey -in "$CERT_FILE" 2>/dev/null || true)"
  key_pub="$(openssl pkey -pubout -in "$KEY_FILE" 2>/dev/null || true)"

  if [ -z "$cert_pub" ] || [ -z "$key_pub" ]; then
    err "Invalid PEM certificate or private key in '${CERT_DIR}/'. Re-run 'make tls-setup'."
    return 1
  fi
  if [ "$cert_pub" != "$key_pub" ]; then
    err "Certificate '${CERT_FILE}' does not match private key '${KEY_FILE}'. Re-run 'make tls-setup'."
    return 1
  fi
  if ! openssl x509 -in "$CERT_FILE" -noout -checkend 0 >/dev/null 2>&1; then
    err "Certificate '${CERT_FILE}' has expired. Re-run 'make tls-setup' to issue a fresh certificate."
    return 1
  fi
}

wait_for_chromium_ssl_init() {
  local attempt
  # Wait for s6-overlay (init-adduser + init-selkies-config) to finish initializing
  # /config/ssl and its initial snakeoil cert so our injection never races or gets clobbered.
  for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if docker exec -u 1000:1000 "$CHROME_CONTAINER" sh -c '
      [ -d /config ] && [ ! -L /config ] && [ -w /config ] &&
      [ -d /config/ssl ] && [ ! -L /config/ssl ] && [ -w /config/ssl ] &&
      [ -f /config/ssl/cert.pem ] && [ -f /config/ssl/cert.key ]
    ' >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  # Fallback if /config is already initialized as 1000:1000 (e.g., manual cert removal)
  if docker exec -u 1000:1000 "$CHROME_CONTAINER" sh -c '
    [ -d /config ] && [ ! -L /config ] && [ -w /config ]
  ' >/dev/null 2>&1; then
    return 0
  fi

  err "Timed out waiting for '${CHROME_CONTAINER}' to finish initializing /config permissions (1000:1000)."
  return 1
}

inject_cert() {
  if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; then
    err "Local TLS certificate not found in '${CERT_DIR}/'. Run 'make tls-setup' first."
    return 1
  fi

  validate_local_cert_pair

  if ! is_chromium_running; then
    warn "Container '${CHROME_CONTAINER}' is not running; skipping live certificate injection."
    return 0
  fi

  info "Injecting locally-trusted TLS certificate into ${CHROME_CONTAINER} (zero host bind mounts)..."

  wait_for_chromium_ssl_init

  # SECURITY: Perform all writes and renames strictly as non-root UID/GID 1000:1000
  # with symlink checks and noclobber (set -C) so a compromised browser (UID 1000)
  # can never trick a root helper into chown/overwriting root-owned files or escalating
  # to UID 0 (which would bypass the shared-netns '--uid-owner 0' Tailnet firewall rule).
  docker exec -u 1000:1000 "$CHROME_CONTAINER" sh -ec '
    umask 077
    [ ! -L /config ] && [ ! -L /config/ssl ]
    mkdir -p /config/ssl
    rm -f -- /config/ssl/.cert.key.tmp /config/ssl/.cert.pem.tmp
  '
  docker exec -i -u 1000:1000 "$CHROME_CONTAINER" sh -ec '
    umask 077
    set -C
    cat > /config/ssl/.cert.key.tmp
  ' < "$KEY_FILE"
  docker exec -i -u 1000:1000 "$CHROME_CONTAINER" sh -ec '
    umask 022
    set -C
    cat > /config/ssl/.cert.pem.tmp
  ' < "$CERT_FILE"
  docker exec -u 1000:1000 "$CHROME_CONTAINER" sh -ec '
    [ ! -L /config ] && [ ! -L /config/ssl ]
    [ ! -L /config/ssl/.cert.key.tmp ] && [ ! -L /config/ssl/.cert.pem.tmp ]
    [ ! -L /config/ssl/cert.key ] && [ ! -L /config/ssl/cert.pem ]
    chmod 600 /config/ssl/.cert.key.tmp
    chmod 644 /config/ssl/.cert.pem.tmp
    touch /config/ssl/.cert.key.tmp /config/ssl/.cert.pem.tmp
    mv -f /config/ssl/.cert.key.tmp /config/ssl/cert.key
    mv -f /config/ssl/.cert.pem.tmp /config/ssl/cert.pem
  '

  # Wait for Selkies (SELKIES_CERT_RELOAD_INTERVAL=5) to serve the injected certificate
  if command -v openssl >/dev/null 2>&1; then
    local expected_fp
    local served_fp=""
    local last_nonempty_fp=""
    local https_port
    local attempt
    expected_fp="$(openssl x509 -in "$CERT_FILE" -noout -fingerprint -sha256 2>/dev/null || true)"
    https_port="$(read_https_port)"
    if [ -n "$expected_fp" ]; then
      for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        served_fp="$(run_with_timeout 3 openssl s_client -connect "127.0.0.1:${https_port}" -servername localhost </dev/null 2>/dev/null \
          | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
        if [ -n "$served_fp" ]; then
          last_nonempty_fp="$served_fp"
        fi
        if [ "$served_fp" = "$expected_fp" ]; then
          ok "Verified: https://127.0.0.1:${https_port} is actively serving your locally-trusted certificate."
          return 0
        fi
        if [ "$attempt" -lt 15 ]; then
          sleep 1
        fi
      done
      if [ -n "$last_nonempty_fp" ]; then
        err "HTTPS endpoint 127.0.0.1:${https_port} did not reload '${CERT_FILE}' within 15s (served fingerprint mismatch)."
        return 1
      fi
      warn "Certificate injected into /config/ssl/; Selkies is still initializing on 127.0.0.1:${https_port} (run 'make verify' shortly)."
      return 0
    fi
  fi

  ok "Certificate injected into ${CHROME_CONTAINER}:/config/ssl/ (Selkies auto-reloads within ~5s)."
}

setup_tls() {
  if ! command -v mkcert >/dev/null 2>&1; then
    err "'mkcert' is not installed."
    printf "\nInstall mkcert first:\n" >&2
    printf "  macOS (Homebrew):      brew install mkcert\n" >&2
    printf "  macOS + Firefox:       brew install mkcert nss\n" >&2
    printf "  Linux (Debian/Ubuntu): sudo apt install -y mkcert libnss3-tools\n" >&2
    printf "  More platforms:        https://github.com/FiloSottile/mkcert#installation\n\n" >&2
    return 1
  fi

  info "Installing mkcert local CA into your system trust store (may prompt for password / Touch ID)..."
  mkcert -install

  (
    umask 077
    mkdir -p -- "$CERT_DIR"
    chmod 700 "$CERT_DIR"
  )

  info "Generating locally-trusted TLS certificate for 127.0.0.1, localhost, and ::1..."
  mkcert -cert-file "$CERT_FILE" -key-file "$KEY_FILE" 127.0.0.1 localhost ::1
  chmod 644 "$CERT_FILE"
  chmod 600 "$KEY_FILE"

  ok "Generated ${CERT_FILE} and ${KEY_FILE} (gitignored, never bind-mounted)."

  if is_chromium_running; then
    inject_cert
  else
    info "Next step: run 'make up' to launch Tailcage with automatic trusted HTTPS injection."
  fi
}

clean_tls() {
  if [ -f "$CERT_FILE" ] || [ -f "$KEY_FILE" ] || [ -d "$CERT_DIR" ]; then
    rm -f -- "$CERT_FILE" "$KEY_FILE"
    rmdir -- "$CERT_DIR" 2>/dev/null || true
    ok "Removed local TLS certificate files from '${CERT_DIR}/'."
    if is_chromium_running; then
      warn "Container '${CHROME_CONTAINER}' is still running with its in-volume /config/ssl copy; run 'make down' to reset to self-signed TLS."
    fi
  else
    info "No local TLS certificates found in '${CERT_DIR}/'; nothing to clean."
  fi
}

usage() {
  printf "Usage: %s {setup|inject|clean}\n" "$0"
  printf "  setup   Install mkcert local CA and generate .certs/cert.pem + .certs/cert.key\n"
  printf "  inject  Copy .certs/ into running %s:/config/ssl/ without bind mounts\n" "$CHROME_CONTAINER"
  printf "  clean   Remove local .certs/ certificate files\n"
}

case "${1:-}" in
  setup)
    setup_tls
    ;;
  inject)
    inject_cert
    ;;
  clean)
    clean_tls
    ;;
  *)
    usage
    exit 1
    ;;
esac
