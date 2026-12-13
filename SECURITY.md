# Security Policy

## Scope & Threat Model

This project provides a disposable, containerized Chromium sandbox whose network egress and DNS resolution are locked to a designated **Tailscale Exit Node** via shared container network-namespace isolation (`network_mode: "service:tailscale"`), capability dropping, and fail-closed `iptables`/`ip6tables` rules.

### In Scope (Considered Security Vulnerabilities)
- **IP or DNS Leaks:** Any browser traffic or DNS lookup escaping via the host's direct WAN/LAN interface instead of `tailscale0` when `make verify` reports healthy status.
- **Host / Local LAN Access Bypass:** Reachability of `host.docker.internal`, the Docker bridge gateway, or host RFC1918 LAN devices from inside `sandbox-chromium`.
- **Tailnet Lateral-Movement Bypass:** Outbound connections from `sandbox-chromium` (`UID 1000`) succeeding against Tailnet CGNAT (`100.64.0.0/10`) or ULA (`fd7a:115c:a1e0::/48`) peer ports, or inbound connections from Tailnet peers bypassing `--shields-up`.
- **Wildcard Exposure or Credential Execution:** Default port bindings exposing the Web UI outside `127.0.0.1`, or helper scripts executing untrusted shell metacharacters from `.env` values.

### Out of Scope (Known Non-Goals)
- **Linux Kernel / Hypervisor Zero-Days:** Containers share the Linux kernel (on Linux) or the OrbStack/Docker Desktop Linux VM kernel (on macOS). Workload isolation against kernel 0-days requires hardware virtualization (e.g., separate physical hardware or Qubes OS).
- **Browser Fingerprinting / Anonymity Networks:** Routing through a Tailscale Exit Node shifts network egress to that Exit Node's IP; it is not an anonymity mixnet (such as Tor/Whonix) and does not defeat application-layer login correlation or advanced Canvas/WebGL fingerprinting.
- **User-Initiated Data Sharing:** Manually pasting host clipboard secrets into the Web UI or downloading/exporting untrusted files to the host.

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for suspected security vulnerabilities.

Instead, report vulnerabilities privately through **GitHub Private Vulnerability Reporting** on this repository:
1. Navigate to the **Security** tab of the repository on GitHub.
2. Click **Advisories** -> **Report a vulnerability**.
3. Include reproduction steps, host OS / container runtime version, and the output of `make verify` (redacting any private IPs or keys).

We aim to acknowledge reports within **72 hours** and coordinate a fix before public disclosure.
