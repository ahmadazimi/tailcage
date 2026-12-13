#!/usr/bin/env bash
set -euo pipefail

CHROME_CONTAINER="sandbox-chromium"
CERT_DIR="${TLS_CERT_DIR:-.certs}"
CERT_FILE="${CERT_DIR}/cert.pem"
KEY_FILE="${CERT_DIR}/cert.key"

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

read_https_port() {
  local port=""
  if [ -f .env ]; then
    port="$(awk -F= '/^[[:space:]]*BROWSER_HTTPS_PORT[[:space:]]*=/ {
      sub(/#.*/, "", $2); gsub(/[[:space:]"'\'']/, "", $2);
      if ($2 != "") p=$2
    } END { print p }' .env)"
  fi
  printf "%s" "${port:-3001}"
}

is_chromium_running() {
  local state
  state="$(docker inspect -f '{{.State.Running}}' "$CHROME_CONTAINER" 2>/dev/null || echo false)"
  [ "$state" = "true" ]
}

inject_cert() {
  if [ ! -f "$CERT_FILE" ] || [ ! -f "$KEY_FILE" ]; then
    err "Local TLS certificate not found in '${CERT_DIR}/'. Run 'make tls-setup' first."
    return 1
  fi

  if ! is_chromium_running; then
    warn "Container '${CHROME_CONTAINER}' is not running; skipping live certificate injection."
    return 0
  fi

  info "Injecting locally-trusted TLS certificate into ${CHROME_CONTAINER} (zero host bind mounts)..."

  docker exec "$CHROME_CONTAINER" mkdir -p /config/ssl
  docker cp "$CERT_FILE" "${CHROME_CONTAINER}:/config/ssl/.cert.pem.tmp"
  docker cp "$KEY_FILE" "${CHROME_CONTAINER}:/config/ssl/.cert.key.tmp"
  docker exec "$CHROME_CONTAINER" sh -ec '
    chown 1000:1000 /config/ssl /config/ssl/.cert.pem.tmp /config/ssl/.cert.key.tmp
    chmod 644 /config/ssl/.cert.pem.tmp
    chmod 600 /config/ssl/.cert.key.tmp
    mv -f /config/ssl/.cert.key.tmp /config/ssl/cert.key
    mv -f /config/ssl/.cert.pem.tmp /config/ssl/cert.pem
  '

  # Wait briefly for Selkies to start/reload the injected certificate when openssl is available
  if command -v openssl >/dev/null 2>&1; then
    local expected_fp
    local served_fp
    local https_port
    local attempt
    expected_fp="$(openssl x509 -in "$CERT_FILE" -noout -fingerprint -sha256 2>/dev/null || true)"
    https_port="$(read_https_port)"
    if [ -n "$expected_fp" ]; then
      for attempt in 1 2 3 4 5 6 7 8 9 10; do
        served_fp="$(openssl s_client -connect "127.0.0.1:${https_port}" -servername localhost </dev/null 2>/dev/null \
          | openssl x509 -noout -fingerprint -sha256 2>/dev/null || true)"
        if [ "$served_fp" = "$expected_fp" ]; then
          ok "Verified: https://127.0.0.1:${https_port} is actively serving your locally-trusted certificate."
          return 0
        fi
        if [ "$attempt" -lt 10 ]; then
          sleep 1
        fi
      done
      warn "Certificate injected into /config/ssl/; Selkies may still be initializing (check logs if warnings persist)."
      return 0
    fi
  fi

  ok "Certificate injected into ${CHROME_CONTAINER}:/config/ssl/ (Selkies auto-reloads within ~5s)."
}

setup_tls() {
  if ! command -v mkcert >/dev/null 2>&1; then
    err "'mkcert' is not installed."
    printf "\nInstall mkcert first:\n" >&2
    printf "  macOS (Homebrew):  brew install mkcert\n" >&2
    printf "  macOS + Firefox:   brew install mkcert nss\n" >&2
    printf "  Linux (Debian):    sudo apt install libnss3-tools && brew install mkcert\n" >&2
    printf "  More platforms:    https://github.com/FiloSottile/mkcert#installation\n\n" >&2
    return 1
  fi

  info "Installing mkcert local CA into your system trust store (may prompt for password / Touch ID)..."
  mkcert -install

  mkdir -p "$CERT_DIR"
  chmod 700 "$CERT_DIR"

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
  if [ -d "$CERT_DIR" ]; then
    rm -rf "$CERT_DIR"
    ok "Removed local TLS certificates directory '${CERT_DIR}/'."
  else
    info "No '${CERT_DIR}/' directory found; nothing to clean."
  fi
}

usage() {
  printf "Usage: %s {setup|inject|clean}\n" "$0"
  printf "  setup   Install mkcert local CA and generate .certs/cert.pem + .certs/cert.key\n"
  printf "  inject  Copy .certs/ into running %s:/config/ssl/ without bind mounts\n" "$CHROME_CONTAINER"
  printf "  clean   Remove local .certs/ directory\n"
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
