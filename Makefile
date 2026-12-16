.PHONY: up down persist-reset verify status logs check tls-setup tls-clean help

COMPOSE := $(shell docker compose version >/dev/null 2>&1 && echo "docker compose" || echo "docker-compose")
PERSIST ?= 0

ifeq ($(PERSIST),1)
COMPOSE_FILES := -f docker-compose.yml -f docker-compose.persist.yml
DOWN_FLAGS := --remove-orphans
SANDBOX_MODE := Persistent (Chromium profile, tabs & Chrome Sync preserved in chromium_persist)
else
COMPOSE_FILES := -f docker-compose.yml
DOWN_FLAGS := -v --remove-orphans
SANDBOX_MODE := Ephemeral (zero-trace; wiped on 'make down')
endif

COMPOSE_CMD := $(COMPOSE) $(COMPOSE_FILES)

help: ## Show available commands
	@awk 'BEGIN {FS = ":.*##"; printf "Available targets:\n"} /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo ""
	@echo "Persistent browser mode (opt-in):"
	@echo "  PERSIST=1 make up      Start with persistent Chromium profile, tabs & Chrome Sync"
	@echo "  PERSIST=1 make down    Stop containers while keeping the chromium_persist volume"
	@echo "  make persist-reset     Permanently wipe the persistent Chromium profile volume"

check: ## Validate compose files, verify.sh, and tls.sh syntax
	@bash -n ./scripts/verify.sh
	@bash -n ./scripts/tls.sh
	@$(COMPOSE) -f docker-compose.yml config -q
	@$(COMPOSE) -f docker-compose.yml -f docker-compose.persist.yml config -q
	@echo "docker-compose.yml, docker-compose.persist.yml, scripts/verify.sh, and scripts/tls.sh syntax are valid."

up: ## Start the hardened Tailscale + Chromium sandbox stack (use PERSIST=1 for persistent profile)
	@if [ ! -f .env ]; then \
		echo "Error: .env file not found. Run 'cp .env.example .env' and populate your values first."; \
		exit 1; \
	fi
	@if grep -qE 'REPLACE_ME|CHANGE_ME|100\.x\.y\.z' .env; then \
		echo "Error: .env still contains placeholder values. Update TS_AUTHKEY, TS_EXIT_NODE, and BROWSER_PASSWORD first."; \
		exit 1; \
	fi
	@$(COMPOSE_CMD) up -d
	@CERT_DIR="$${TLS_CERT_DIR:-.certs}"; \
	TLS_MODE="self-signed — run 'make tls-setup' for trusted HTTPS"; \
	if [ -f "$${CERT_DIR}/cert.pem" ] && [ -f "$${CERT_DIR}/cert.key" ]; then \
		if bash ./scripts/tls.sh inject; then \
			TLS_MODE="trusted TLS from $${CERT_DIR}/"; \
		else \
			TLS_MODE="TLS reload pending/failed — run 'make verify' to check"; \
		fi; \
	fi; \
	HTTP_PORT="$${BROWSER_HTTP_PORT:-$$(awk -F= '/^[[:space:]]*(export[[:space:]]+)?BROWSER_HTTP_PORT[[:space:]]*=/ {sub(/#.*/, "", $$2); gsub(/[[:space:]"'\'']/, "", $$2); p=$$2} END {print p}' .env)}"; \
	HTTP_PORT="$${HTTP_PORT:-3000}"; \
	HTTPS_PORT="$${BROWSER_HTTPS_PORT:-$$(awk -F= '/^[[:space:]]*(export[[:space:]]+)?BROWSER_HTTPS_PORT[[:space:]]*=/ {sub(/#.*/, "", $$2); gsub(/[[:space:]"'\'']/, "", $$2); p=$$2} END {print p}' .env)}"; \
	HTTPS_PORT="$${HTTPS_PORT:-3001}"; \
	echo ""; \
	echo "Sandbox started and Tailscale Exit Node is healthy."; \
	echo "  Mode:                   $(SANDBOX_MODE)"; \
	echo "  HTTPS UI ($${TLS_MODE}): https://127.0.0.1:$${HTTPS_PORT}"; \
	echo "  HTTP  UI:               http://127.0.0.1:$${HTTP_PORT}"; \
	echo "Run 'make verify' before browsing to confirm Exit Node routing and zero leaks."

down: ## Stop stack (default wipes volumes; PERSIST=1 preserves chromium_persist)
	@$(COMPOSE_CMD) down $(DOWN_FLAGS)
	@if [ "$(PERSIST)" = "1" ]; then \
		echo "Sandbox stopped cleanly (Tailscale state wiped; persistent Chromium profile preserved in chromium_persist)."; \
	else \
		echo "Sandbox destroyed cleanly (containers, networks, and ephemeral volumes wiped)."; \
	fi

persist-reset: ## Permanently wipe the persistent Chromium profile volume
	@$(COMPOSE) -f docker-compose.yml -f docker-compose.persist.yml down -v --remove-orphans
	@echo "Persistent sandbox reset cleanly (containers, networks, and chromium_persist volume wiped)."

verify: ## Run automated Exit Node, DNS, and host/LAN isolation checks
	@bash ./scripts/verify.sh

status: ## Show container health and Tailscale connection status
	@$(COMPOSE_CMD) ps
	@echo ""
	@$(COMPOSE_CMD) exec tailscale tailscale --socket=/run/tailscale/tailscaled.sock status

logs: ## Follow logs for both containers
	@$(COMPOSE_CMD) logs -f

tls-setup: ## Generate locally-trusted HTTPS certificate via mkcert (zero bind mounts)
	@bash ./scripts/tls.sh setup

tls-clean: ## Remove generated local TLS certificates (.certs/)
	@bash ./scripts/tls.sh clean
