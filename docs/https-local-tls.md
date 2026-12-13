# Trusted Local HTTPS (`https://127.0.0.1:3001`) Without Host Bind Mounts

This guide explains **why** `https://127.0.0.1:3001` fails or shows browser security errors out of the box in Tailcage, and how to enable **zero-warning, locally-trusted HTTPS** across Chrome, Arc, Brave, Safari, and Firefox while strictly preserving Tailcage's **zero host filesystem bind mounts** security invariant.

---

## The Problem: Why `https://127.0.0.1:3001` Breaks Out of the Box

`lscr.io/linuxserver/chromium` (powered by Selkies) serves its Web UI on two container ports:
- **Port `3000` (HTTP):** Plain HTTP (`http://127.0.0.1:3000`).
- **Port `3001` (HTTPS):** TLS endpoint (`https://127.0.0.1:3001`) reading `/config/ssl/cert.pem` and `/config/ssl/cert.key`.

Because Tailcage mounts **zero host directories** and wipes the disposable `chromium_config` volume on every `make down`, `/config/ssl/cert.pem` does not exist when the container boots. Selkies automatically falls back to generating a brand-new **self-signed certificate** on every launch:

1. **Untrusted Authority (`NET::ERR_CERT_AUTHORITY_INVALID`):** No local root CA signs the auto-generated certificate, so Chrome, Arc, Brave, and Firefox block the page with *"Your connection is not private"*.
2. **10-Year Validity Rejection on macOS / Safari:** Selkies' auto-generated self-signed certificate carries a **10-year (3,650-day)** validity period. Apple's macOS TLS policy strictly rejects server certificates valid for more than **825 days**—even if manually added to Keychain—and Safari frequently blocks `wss://` WebSocket streaming connections to untrusted self-signed endpoints, causing a blank screen or silent connection failure.
3. **Ephemeral Reset on Every Teardown:** Even if you click through the warning once, running `make down` destroys `chromium_config`, causing the next `make up` to generate a completely different self-signed fingerprint.
4. **Why a Standard Docker Bind Mount Is NOT Allowed:** Mounting `./certs:/config/ssl:ro` directly into `sandbox-chromium` would violate Tailcage's **Zero Host Filesystem Exposure** invariant—and both `make verify` (`scripts/verify.sh`) and GitHub Actions CI (`.github/workflows/ci.yml`) intentionally fail if any `bind` mount is present on `sandbox-chromium`.

---

## The Solution: `mkcert` + Ephemeral `docker cp` Injection + Live Reload

Tailcage solves this cleanly with three cooperating pieces:

```text
Host OS (macOS / Linux)
  │
  │  1. One-time setup (`make tls-setup`):
  │     - Installs mkcert's local Root CA into the OS/browser trust store
  │     - Issues a compliant (~821-day) leaf cert for 127.0.0.1, localhost, ::1
  │     - Saves leaf cert/key to gitignored `.certs/` (root CA NEVER leaves host)
  │
  │  2. On every `make up` (via `scripts/tls.sh inject`):
  │     - Copies `.certs/cert.pem` & `.certs/cert.key` via `docker cp` into
  │       temporary files inside `sandbox-chromium:/config/ssl/`
  │     - Sets `chown 1000:1000`, `chmod 600` on key, and atomically `mv -f`
  │     - ZERO host bind mounts on `sandbox-chromium` (`make verify` passes 100%)
  │
  ▼
sandbox-chromium (`SELKIES_CERT_RELOAD_INTERVAL=5`)
  └─► Detects the updated certificate and hot-reloads HTTPS on port 3001 live!
      Wiped completely on `make down`.
```

### Why This Preserves Tailcage's Security Model
- **Zero Host Bind Mounts:** `docker inspect` still reports zero `bind` mounts on `sandbox-chromium`; `make verify` and CI invariants stay 100% green.
- **Root CA Isolation:** `mkcert`'s Root CA private key stays strictly in your host OS keychain/application directory and is **never** copied into any container. Only the localhost leaf certificate (`127.0.0.1`, `localhost`, `::1`) and its leaf key are injected.
- **Atomic Replacement & Least-Privilege Permissions:** `scripts/tls.sh inject` writes to hidden `.tmp` paths, sets `chown 1000:1000` and `chmod 600` on the private key first, and then atomically moves them into `/config/ssl/cert.key` and `/config/ssl/cert.pem` so Selkies never reads a half-written file.
- **Zero-Trace Container Teardown:** Running `make down` wipes the `chromium_config` volume including the in-container copy of the certificate. Host `.certs/` is listed in `.gitignore` so private keys are never committed to version control.

---

## Step-by-Step Setup

### 1. Install `mkcert`

- **macOS (Homebrew):**
  ```bash
  brew install mkcert
  # Optional: include `nss` if you also use Firefox on macOS
  brew install nss
  ```
- **Linux (Debian / Ubuntu):**
  ```bash
  sudo apt update && sudo apt install -y libnss3-tools
  # Install mkcert binary (via Homebrew on Linux or GitHub Releases)
  brew install mkcert
  ```
  *(See the [official mkcert installation guide](https://github.com/FiloSottile/mkcert#installation) for Arch, Fedora, Nix, etc.)*

### 2. Run One-Time Local TLS Setup

From the Tailcage repository root:

```bash
make tls-setup
```

What this does:
1. Runs `mkcert -install` to register your local CA in the OS trust store (macOS will prompt once for your admin password or Touch ID).
2. Generates `.certs/cert.pem` and `.certs/cert.key` (`0600`) valid for `127.0.0.1`, `localhost`, and `::1` (<= 825 days, fully compliant with macOS/Safari and Chromium policies).
3. If `sandbox-chromium` is already running, immediately injects the certificate and waits until Selkies live-reloads it.

### 3. Launch and Verify

```bash
make up
make verify
```

- `make up` automatically detects `.certs/cert.pem` and `.certs/cert.key` and injects them into `sandbox-chromium:/config/ssl/` on every launch.
- `make verify` confirms:
  - Zero host filesystem bind mounts on `sandbox-chromium` (`[PASS]`).
  - All published ports strictly bound to `127.0.0.1` (`[PASS]`).
  - `https://127.0.0.1:3001` is actively serving the exact SHA-256 fingerprint of `.certs/cert.pem` (`[PASS]`).

Now open **`https://127.0.0.1:3001`** (or **`https://localhost:3001`**) in Chrome, Arc, Brave, Safari, or Firefox—you should get a clean, trusted HTTPS connection with working WebCodecs and `wss://` streaming and zero certificate warnings.

---

## Cleanup & Revocation

- **Remove local generated certs from the repository:**
  ```bash
  make tls-clean
  ```
  Tailcage will seamlessly fall back to Selkies' built-in self-signed HTTPS behavior on the next `make up`.
- **Completely remove the `mkcert` Root CA from your host trust store (optional):**
  ```bash
  mkcert -uninstall
  ```

---

## Troubleshooting

| Symptom | Cause & Fix |
| :--- | :--- |
| Browser still shows `NET::ERR_CERT_AUTHORITY_INVALID` after `make up` | The `mkcert` Root CA is not yet trusted by your OS keychain. Run `mkcert -install` (or `make tls-setup`) in your terminal and approve the macOS Keychain / sudo prompt, then restart your browser. |
| Works in Chrome/Safari, but Firefox still warns | Firefox maintains its own NSS trust store. On macOS, run `brew install nss && mkcert -install`, then restart Firefox. |
| `ERR_SSL_PROTOCOL_ERROR` on `https://127.0.0.1:3000` | Port `3000` is plain HTTP only. Always use port **`3001`** (or your custom `BROWSER_HTTPS_PORT`) with `https://`. |
| Running stack didn't pick up newly created certs | Run `bash ./scripts/tls.sh inject` directly—Selkies (`SELKIES_CERT_RELOAD_INTERVAL=5`) hot-reloads the certificate within ~5 seconds with zero downtime. |
| Custom `BROWSER_HTTPS_PORT` in `.env` | Both `scripts/tls.sh` and `scripts/verify.sh` automatically read `BROWSER_HTTPS_PORT` from `.env` (defaulting to `3001`). |
