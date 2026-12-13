.PHONY: up down verify status logs check tls-setup tls-clean help

COMPOSE := $(shell docker compose version >/dev/null 2>&1 && echo "docker compose" || echo "docker-compose")

help: ## Show available commands
	@awk 'BEGIN {FS = ":.*##"; printf "Available targets:\n"} /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-10s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

check: ## Validate docker-compose.yml, verify.sh, and tls.sh syntax
	@bash -n ./scripts/verify.sh
	@bash -n ./scripts/tls.sh
	@$(COMPOSE) config -q && echo "docker-compose.yml, scripts/verify.sh, and scripts/tls.sh syntax are valid."

up: ## Start the hardened Tailscale + Chromium sandbox stack
	@if [ ! -f .env ]; then \
		echo "Error: .env file not found. Run 'cp .env.example .env' and populate your values first."; \
		exit 1; \
	fi
	@if grep -qE 'REPLACE_ME|CHANGE_ME|100\.x\.y\.z' .env; then \
		echo "Error: .env still contains placeholder values. Update TS_AUTHKEY, TS_EXIT_NODE, and BROWSER_PASSWORD first."; \
		exit 1; \
	fi
	@$(COMPOSE) up -d
	@TLS_MODE="self-signed — run 'make tls-setup' for trusted HTTPS"; \
	if [ -f .certs/cert.pem ] && [ -f .certs/cert.key ]; then \
		bash ./scripts/tls.sh inject; \
		TLS_MODE="trusted TLS from .certs/"; \
	fi; \
	HTTP_PORT=$$(awk -F= '/^[[:space:]]*BROWSER_HTTP_PORT[[:space:]]*=/ {sub(/#.*/, "", $$2); gsub(/[[:space:]"'\'']/, "", $$2); if ($$2 != "") p=$$2} END {print (p ? p : "3000")}' .env); \
	HTTPS_PORT=$$(awk -F= '/^[[:space:]]*BROWSER_HTTPS_PORT[[:space:]]*=/ {sub(/#.*/, "", $$2); gsub(/[[:space:]"'\'']/, "", $$2); if ($$2 != "") p=$$2} END {print (p ? p : "3001")}' .env); \
	echo ""; \
	echo "Sandbox started and Tailscale Exit Node is healthy."; \
	echo "  HTTPS UI ($${TLS_MODE}): https://127.0.0.1:$${HTTPS_PORT}"; \
	echo "  HTTP  UI:               http://127.0.0.1:$${HTTP_PORT}"; \
	echo "Run 'make verify' before browsing to confirm Exit Node routing and zero leaks."

down: ## Completely destroy containers, networks, and volumes (zero-trace reset)
	@$(COMPOSE) down -v --remove-orphans
	@echo "Sandbox destroyed cleanly (containers, networks, and volumes wiped)."

verify: ## Run automated Exit Node, DNS, and host/LAN isolation checks
	@bash ./scripts/verify.sh

status: ## Show container health and Tailscale connection status
	@$(COMPOSE) ps
	@echo ""
	@$(COMPOSE) exec tailscale tailscale --socket=/run/tailscale/tailscaled.sock status

logs: ## Follow logs for both containers
	@$(COMPOSE) logs -f

tls-setup: ## Generate locally-trusted HTTPS certificate via mkcert (zero bind mounts)
	@bash ./scripts/tls.sh setup

tls-clean: ## Remove generated local TLS certificates (.certs/)
	@bash ./scripts/tls.sh clean
