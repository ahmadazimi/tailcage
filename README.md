# Tailcage: Hardened Tailscale Exit-Node Browser Sandbox

Tailcage runs a disposable, hardened Chromium browser in Docker routed 100% through a Tailscale Exit Node with zero host Tailnet, LAN, or file exposure.

> **Quick Summary:** **Tailcage** is an open-source Docker Compose browser sandbox for **macOS (Apple Silicon & Intel)** and **Linux (`x86_64` & `ARM64`)**. Using container sidecar networking (`network_mode: "service:tailscale"`), it forces 100% of Chromium traffic and DNS queries through an encrypted WireGuard tunnel to your designated **Tailscale Exit Node** while keeping your host OS completely off the Tailnet, blocking local LAN and Tailnet lateral peer access, storing Tailscale state strictly in RAM (`tmpfs`), and mounting zero host directories.

---

## Why Tailcage? (Use Cases & Comparison)

Installing Tailscale directly on a workstation and enabling an Exit Node routes **all** host applications through the tunnel, disrupts local LAN/VPN workflows, and joins your host machine to the remote Tailnet. Running an unhardened browser container alone leaks local DNS or exposes `host.docker.internal` and RFC1918 LAN devices.

**Common Use Cases:**
- **Application-Scoped Exit Node Browsing:** Route a single disposable Chromium session through a remote VPS, home-lab, or Mullvad Tailscale Exit Node while your macOS or Linux host stays on its native connection.
- **Zero-Trust Link & OSINT Research:** Inspect untrusted URLs inside a non-root, capability-dropped container with RAM-only VPN state, zero host bind mounts, and a one-command wipe (`make down`).
- **Geo-IP & Multi-Region Web Testing:** Test regional web behavior and CDN routing through remote Tailscale Exit Nodes without reconfiguring host networking or leaking local WebRTC/DNS metadata.

| Capability / Security Boundary | Tailcage (Sidecar Sandbox) | Host-Installed Tailscale Client | Standard Docker Browser Container |
| :--- | :--- | :--- | :--- |
| **Host OS stays off the Tailnet** | **Yes** (container-only ephemeral node) | No (entire host joins Tailnet) | N/A (no built-in Exit Node tunnel) |
| **Routes only the sandboxed browser** | **Yes** (host apps unaffected) | No (routes entire host OS traffic) | Yes (uses host's raw WAN IP) |
| **Inherent network-namespace Kill Switch** | **Yes** (`network_mode: "service:tailscale"`) | Partial (OS firewall dependent) | No |
| **Host LAN & `host.docker.internal` blocked** | **Yes** (enforced + verified via `make verify`) | Optional (`--exit-node-allow-lan-access`) | No (LAN reachable by default) |
| **Tailnet peer lateral movement blocked** | **Yes** (`tag:sandbox` + `iptables` CGNAT/ULA block) | Depends on user ACLs | N/A |
| **Zero host filesystem bind mounts** | **Yes** (`tmpfs` RAM state + disposable volume) | No (runs directly on host OS) | Often mounts host `~/Downloads` |

---

## Architecture

```text
Host OS — macOS or Linux (NOT on Tailnet, zero folders mounted)
  │
  │  127.0.0.1:3001 (HTTPS) / 127.0.0.1:3000 (HTTP) + HTTP Basic Auth
  ▼
┌──────────────────────────────────────────────────────────┐
│ Shared Network Namespace (container: sandbox-tailscale)  │
│                                                          │
│  ┌─────────────────────────┐  ┌───────────────────────┐  │
│  │ sandbox-chromium        │  │ sandbox-tailscale     │  │
│  │ (linuxserver/chromium)  │  │ (tailscale/tailscale) │  │
│  │ - Multi-arch (ARM/x64)  │  │ - Kernel TUN mode     │  │
│  │ - No NET_ADMIN/NET_RAW  │  │ - tmpfs state (RAM)   │  │
│  │ - WebRTC UDP disabled   │  │ - Exit Node enforced  │  │
│  │ - Disposable volume     │  │ - LAN access disabled │  │
│  └───────────┬─────────────┘  └───────────┬───────────┘  │
│              └──────────► tailscale0 ─────┘              │
└───────────────────────────────┬──────────────────────────┘
                                │ Encrypted WireGuard Tunnel
                                ▼
                   Tailscale Exit Node ──► Public Internet
```

### Key Hardening Controls
- **Inherent Kill Switch:** `chromium` runs with `network_mode: "service:tailscale"` and waits on `tailscale`'s `service_healthy` check (verifying both `BackendState == Running` and `ExitNodeStatus.Online == true`). If the Exit Node tunnel drops, Chromium has no fallback route.
- **Least-Privilege Capability Split:** `tailscale` drops `ALL` Linux capabilities and adds only `NET_ADMIN` + `NET_RAW` with `no-new-privileges:true`. `chromium` explicitly drops `NET_ADMIN`, `NET_RAW`, `SYS_ADMIN`, `SYS_MODULE`, `SYS_PTRACE`, `NET_BIND_SERVICE`, and `MKNOD` so a compromised browser process cannot alter the shared network namespace or firewall rules.
- **Fail-Closed LAN & Tailnet Lateral Isolation + Working Localhost UI:** Enforces `--exit-node-allow-lan-access=false` (blocking host LAN subnets and `host.docker.internal`), `--shields-up` (blocking all inbound Tailnet connections), and fail-closed `iptables`/`ip6tables` rules on `tailscale0` that permit only MagicDNS (`100.100.100.100` & `fd7a:115c:a1e0::fe35:8801`) and `tailscaled` (UID 0) PeerAPI/DoH forwarding while rejecting all outbound connections from Chromium (UID 1000) to Tailnet peers (`100.64.0.0/10` and `fd7a:115c:a1e0::/48`). A surgical return-only policy-routing rule (`ip rule add to "$GW/32" ipproto tcp sport 3000/3001 lookup main pref 5200/5201`) permits **only** return packets from Web UI ports `3000`/`3001` back to the Docker bridge gateway so `127.0.0.1` stays reachable on the host.
- **Zero Host Filesystem Exposure:** Zero host bind mounts exist. Tailscale node state lives strictly in RAM (`tmpfs`), and Chromium's `/config` uses a disposable Docker volume wiped cleanly on `make down`.
- **Anti-Leak Browser Flags:** Disables non-proxied WebRTC UDP (`--force-webrtc-ip-handling-policy=disable_non_proxied_udp`), mDNS/Cast LAN discovery (`MediaRouter`), background networking, sync, telemetry, and crash reporting.

---

## Prerequisites

1. **Container Runtime:**
   - **macOS (Apple Silicon M1–M4 or Intel):** [OrbStack](https://orbstack.dev/) (recommended on Apple Silicon for low memory overhead and fast ARM64 Linux networking) or Docker Desktop for Mac.
   - **Linux (`x86_64` or `ARM64`):** Docker Engine with Docker Compose v2 (`docker compose`) and `/dev/net/tun` available.
2. **Tailscale Exit Node:** An approved Exit Node accessible to your Tailnet (self-hosted VPS, home router, shared-in node, or Mullvad Exit Node).
3. **Tailscale DNS Settings (Recommended for Zero DNS Leaks):**
   In the Tailscale Admin Console -> **DNS**:
   - Configure **Global Nameservers** (e.g., Cloudflare `1.1.1.1` or Quad9 `9.9.9.9`).
   - Enable **Override DNS servers** so the sandbox never falls back to local resolvers.

---

## Quick Start

### Step 1: Apply the Tailscale Policy (`grants`)

In the Tailscale Admin Console -> **Access Controls**, define `tag:sandbox` in `tagOwners` and add a **grant** (Tailscale's modern policy syntax replacing legacy `acls`) that permits `tag:sandbox` to reach **only** the public internet via an Exit Node (`autogroup:internet`) and blocks all lateral and inbound Tailnet connections.

> **Critical Policy Warning:** Tailscale's default starter policy allows `"src": ["*"]`, which matches tagged nodes including `tag:sandbox`! Replace wildcard `"*"` rules with `autogroup:member` (or explicit groups/tags) so `tag:sandbox` is never included in an allow-all rule.

```jsonc
{
  "tagOwners": {
    "tag:sandbox": ["autogroup:admin"]
  },
  "grants": [
    // Replace any default wildcard rule ("src": ["*"]) with member-scoped grants
    // so regular devices never implicitly grant access to or from tag:sandbox.
    {
      "src": ["autogroup:member"],
      "dst": ["autogroup:member", "autogroup:internet"],
      "ip": ["*"]
    },

    // Hardened Tailcage Sandbox Grant:
    // - Allows outbound internet traffic ONLY through an approved Exit Node.
    // - Blocks all sandbox-to-Tailnet lateral movement.
    // - Blocks all inbound connections from any Tailnet device into tag:sandbox
    //   (Tailscale is deny-by-default, tag:sandbox is never listed in dst, and
    //   the container also enforces --shields-up at the node layer).
    {
      "src": ["tag:sandbox"],
      "dst": ["autogroup:internet"],
      "ip": ["*"]
    }
  ]
}
```

### Step 2: Generate an Ephemeral Auth Key

In the Tailscale Admin Console -> **Settings** -> **Keys** -> **Generate auth key**:
- **Reusable:** Off (strictest: one-time key per session) or On (convenient for repeated ephemeral sessions; set a short expiry and rotate regularly).
- **Ephemeral:** **ON** (mandatory—automatically removes the sandbox node from your Tailnet after teardown).
- **Pre-approved:** ON (recommended if device approval is enabled on your Tailnet).
- **Tags:**
  - **Exit Node inside your own Tailnet (recommended):** Select **`tag:sandbox`** and set `TS_TAG_ARGS=--advertise-tags=tag:sandbox` in `.env`.
  - **Shared-in (external) Exit Node:** Leave **Tags unchecked** and leave `TS_TAG_ARGS=` empty in `.env`. Tailscale does not permit tagged devices to use `Shared in` Exit Nodes; Tailcage still enforces strict isolation at the container layer via `--shields-up` and the fail-closed `tailscale0` `iptables`/`ip6tables` firewall.

### Step 3: Clone, Configure `.env` & Launch

```bash
# 1. Clone Tailcage and create your local environment file (gitignored)
git clone https://github.com/ahmadazimi/tailcage.git
cd tailcage
cp .env.example .env

# 2. Edit .env and fill in:
#    - TS_AUTHKEY         (your Ephemeral auth key)
#    - TS_EXIT_NODE       (your Exit Node Tailscale IP 100.x.y.z or MagicDNS hostname)
#    - TS_TAG_ARGS        (--advertise-tags=tag:sandbox for owned exit nodes; empty for shared-in)
#    - BROWSER_USER       (Web UI HTTP Basic Auth username)
#    - BROWSER_PASSWORD   (strong password for the Web UI)
#    - BROWSER_HTTPS_PORT (optional: defaults to 3001; change if 3000/3001 is in use locally)
#    - EXPECTED_EXIT_IP   (optional: Exit Node public IPv4 for strict verification)

# 3. Launch the hardened sandbox stack
make up

# 4. Run automated 5-layer security & leak checks before browsing
make verify
```

Once `make verify` passes all checks, open the isolated browser UI on your host:
- **HTTPS (recommended primary endpoint):** `https://127.0.0.1:3001` (or your custom `BROWSER_HTTPS_PORT`)
  - *Tip:* Out of the box, port `3001` uses an ephemeral self-signed certificate that triggers browser warnings (and breaks `wss://` in Safari). Run `make tls-setup` once to enable **zero-warning locally-trusted HTTPS** with `mkcert` while keeping zero host bind mounts—see [docs/https-local-tls.md](docs/https-local-tls.md).
- **HTTP:** `http://127.0.0.1:3000` (or your custom `BROWSER_HTTP_PORT`)

### Zero-Trace Teardown & Maintenance Commands

```bash
make tls-setup # One-time mkcert setup for trusted local HTTPS (zero bind mounts)
make tls-clean # Remove local generated TLS certs (.certs/)
make down      # Destroy containers, networks, and the disposable Chromium volume
make check     # Validate compose files, scripts/verify.sh, and scripts/tls.sh syntax
make status    # Inspect container health and live Tailscale connection status
make logs      # Follow real-time logs from both containers
```

### Persistent Browser Profile (Opt-In)

Default `make up` / `make down` remains 100% ephemeral (zero-trace). When you want Chromium sessions, logins, open tabs (`--restore-last-session`), and Chrome Sync to survive container restarts while keeping full Tailscale network isolation and zero host bind mounts, use `PERSIST=1` (powered by [docker-compose.persist.yml](docker-compose.persist.yml)):

```bash
PERSIST=1 make up    # Start with dedicated `chromium_persist` volume, tab restore & Chrome Sync
PERSIST=1 make down  # Stop containers & wipe Tailscale RAM state while keeping `chromium_persist`
make persist-reset   # Permanently wipe the `chromium_persist` volume
```

> **Note:** Because `chromium_persist` is isolated from the default `chromium_config` volume, running plain `make down` will not delete your persistent profile.

---

## Security Boundaries & Operational Hardening

### Runtime Hardening Recommendations
- **macOS (OrbStack):**
  - In **Settings -> System**, disable **SSH agent forwarding** and unnecessary host integrations if unused by other projects.
  - Keep **File sharing** restricted (Tailcage mounts zero host paths regardless).
  - Note that OrbStack's convenience host-to-container `.orb.local` domains expose container HTTP ports locally to your Mac; this does not expose your Mac to the container, and the Web UI enforces `CUSTOM_USER` / `PASSWORD`.
- **macOS (Docker Desktop):**
  - In **Settings -> Resources -> File sharing**, remove broad mounts (such as `/Users`) if not required by other workloads.
  - Keep **Use Rosetta for x86_64/amd64 emulation** disabled on Apple Silicon if unused (both images run natively on ARM64).
- **Linux (Docker Engine):**
  - Never mount `/var/run/docker.sock` into sandbox containers, and ensure host firewall rules do not DNAT external interfaces to `127.0.0.1`.
- **Reproducible Image Pinning:**
  - `TS_IMAGE_TAG` defaults to `stable` and `CHROMIUM_IMAGE_TAG` defaults to `latest` (for latest Chromium CVE fixes). Override either tag or append an `@sha256:...` digest in `.env` for strict build reproducibility.

### Residual Boundaries
- **Shared Linux Kernel:** Container isolation relies on Linux namespaces, cgroups, seccomp, and capability dropping inside the Linux kernel (or the OrbStack/Docker Desktop Linux VM on macOS). It is substantially stronger than running a host browser, though not equivalent to dedicated air-gapped hardware or a Type-1 hypervisor OS such as Qubes OS.
- **Clipboard & Downloads:** Avoid pasting sensitive host clipboard secrets into the browser UI tab or manually exporting untrusted files out of the sandbox.
- **Browser Fingerprinting:** While `TZ=UTC` and anti-telemetry flags reduce passive leakage, advanced web fingerprinting (Canvas, WebGL, viewport dimensions) remains possible inside any Chromium session.

---

## Frequently Asked Questions (FAQ)

### How do I route only a browser through a Tailscale Exit Node without installing Tailscale on my host?
Tailcage runs an ephemeral Tailscale client inside an isolated Docker container and attaches a Chromium browser container directly to its network namespace. Your macOS or Linux host never installs Tailscale or joins the Tailnet; you simply access the isolated browser over localhost (`127.0.0.1:3001`) while local host apps keep using your normal internet connection.

### What happens if the Tailscale Exit Node disconnects while browsing in Tailcage?
Tailcage enforces an inherent network-namespace kill switch. The Chromium container has no independent network interface, default gateway, or `NET_ADMIN` capability; it shares `sandbox-tailscale` exclusively and starts only after the Exit Node healthcheck passes. If the Exit Node tunnel drops or becomes unreachable, browser traffic stops immediately rather than falling back to your host IP.

### Can Tailcage use a shared-in external Tailscale Exit Node or Mullvad Exit Node?
Yes. For Exit Nodes owned by your Tailnet, assign `tag:sandbox` via `TS_TAG_ARGS=--advertise-tags=tag:sandbox` to enforce Tailscale grant isolation. For shared-in external Exit Nodes (where Tailscale disallows tagged devices), leave `TS_TAG_ARGS` empty; Tailcage still blocks inbound Tailnet connections with `--shields-up` and rejects outbound peer connections (`100.64.0.0/10` and `fd7a:115c:a1e0::/48`) using fail-closed container `iptables` and `ip6tables` rules.

### Does Tailcage work on Apple Silicon Macs (OrbStack / Docker Desktop) and Linux?
Yes. Tailcage uses official multi-architecture `arm64` and `amd64` images (`tailscale/tailscale` and `lscr.io/linuxserver/chromium`) that run natively without x86 emulation on Apple Silicon Macs (M1, M2, M3, M4) via OrbStack or Docker Desktop, Intel Macs, and Linux hosts (`x86_64` and `ARM64`) running Docker Engine with `/dev/net/tun` and Docker Compose v2.

---

## References & Further Reading

- [Trusted Local HTTPS Setup Guide (`docs/https-local-tls.md`)](docs/https-local-tls.md)
- [Tailscale Exit Nodes Documentation](https://tailscale.com/kb/1103/exit-nodes)
- [Tailscale Access Control Grants (`grants`) Specification](https://tailscale.com/kb/1324/acl-grants)
- [Tailscale Ephemeral Nodes Documentation](https://tailscale.com/kb/1111/ephemeral-nodes)
- [LinuxServer.io Chromium Container Documentation](https://docs.linuxserver.io/images/docker-chromium/)

---

## Security, License & Legal Disclaimer

- **Security Policy:** See [SECURITY.md](SECURITY.md) for threat-model scope and private vulnerability reporting instructions.
- **License:** Released under the [MIT License](LICENSE).
- **Disclaimer & Acceptable Use:** Tailcage is provided "AS IS", without warranty of any kind, strictly for lawful privacy protection, defensive browser isolation, QA testing, and authorized security research on networks and Exit Nodes you own or have explicit permission to use. Users are solely responsible for verifying their own configuration (`make verify`) and complying with all applicable laws and service terms; the authors and contributors assume no liability for misconfiguration, leaks, damages, or misuse.
- **Trademark Notice:** Tailcage is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Tailscale Inc. Tailscale® is a registered trademark of Tailscale Inc.
