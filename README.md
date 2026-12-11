# ssh-reverse-proxy-tunnel

An Agent Skill (compatible with **Antigravity CLI (`agy`)**, **OpenAI Codex CLI (`codex`)**, and other `SKILL.md`-compatible agents) for setting up, migrating, and troubleshooting a persistent **SSH reverse proxy tunnel** from a jump host (Windows/WSL2, Linux, or macOS) to an offline remote Linux server.

## Architecture

```text
[Any Terminal B/C] --(plain ssh)--> [Offline Linux Server: 127.0.0.1:17890]
                                     (runs agy / codex / python / git)
                                              ^
                                              | SSH -R 127.0.0.1:17890:... (keepalive + auto-reconnect)
                                              |
                                    [Jump Host (Computer A)]
                                       ├─ local-tun mode (recommended on WSL2 with TUN):
                                       │    127.0.0.1:17891 (scripts/local-tun-proxy.py) -> OS/TUN stack
                                       └─ host-port mode (no TUN):
                                            <gateway_ip>:<proxy_port> (dynamically resolved)
```

### Key Highlights
- **Single jump host + zero-config multi-terminal access**: Only Computer A maintains the keepalive reverse tunnel; any other computer simply runs `ssh user@server` and automatically inherits the proxy environment via `~/.bashrc`.
- **1:1 routing parity on WSL2 (`local-tun` mode)**: Bundles a zero-dependency Python 3 `asyncio` HTTP/HTTPS `CONNECT` proxy ([`scripts/local-tun-proxy.py`](./scripts/local-tun-proxy.py)) so remote traffic follows the jump host's exact OS/TUN path—avoiding mismatched mixed-port vs TUN routing and rotating/geo-blocked exit IPs.
- **Supports both `agy` and `codex`**: Handles HTTP/2, SSE, and `wss://` WebSocket upgrades, clears conflicting `all_proxy`/`ALL_PROXY` variables, and documents standalone per-server OAuth login (`agy`, `codex login --device-auth`, `ssh -L 1455`, and API key mode).
- **Battle-tested troubleshooting**: Covers TUN private-LAN hijacking, geo-location `400` / `LOCATION_NOT_ELIGIBLE` / `unsupported_country_region_territory` / `403`, HTTP/2 connection pinning across multiple CLI sessions, idle OAuth refresh timeouts, and `GODEBUG=http2client=0` caveats ([`references/troubleshooting.md`](./references/troubleshooting.md)).

---

## Installation

### Antigravity CLI (`agy`)
Clone into your global skills directory:
```bash
git clone https://github.com/jupiter-thersday/ssh-reverse-proxy-tunnel.git \
  ~/.gemini/config/skills/ssh-reverse-proxy-tunnel
```
Or into a specific repository's `.agents/skills/ssh-reverse-proxy-tunnel`.

### OpenAI Codex CLI (`codex`)
- **Linux / macOS / WSL2**:
  ```bash
  git clone https://github.com/jupiter-thersday/ssh-reverse-proxy-tunnel.git \
    ~/.codex/skills/ssh-reverse-proxy-tunnel
  ```
- **Windows (PowerShell)**:
  ```powershell
  git clone https://github.com/jupiter-thersday/ssh-reverse-proxy-tunnel.git `
    "$env:USERPROFILE\.codex\skills\ssh-reverse-proxy-tunnel"
  ```

---

## Repository Structure

```text
ssh-reverse-proxy-tunnel/
├── SKILL.md                      # Main Agent Skill runbook
├── README.md                     # Overview and installation instructions
├── LICENSE                       # MIT License
├── scripts/
│   ├── local-tun-proxy.py        # Lightweight asyncio HTTP/HTTPS CONNECT forward proxy
│   └── ssh-reverse-tunnel.sh     # Keepalive & auto-reconnect reverse tunnel daemon
└── references/
    └── troubleshooting.md        # Real-world diagnostics and fixes
```

## Quick Script Usage

```bash
chmod +x scripts/local-tun-proxy.py scripts/ssh-reverse-tunnel.sh

# Start detached reverse tunnel using jump host's OS/TUN network (default mode)
TUNNEL_REMOTE_HOST=myserver ./scripts/ssh-reverse-tunnel.sh start
TUNNEL_REMOTE_HOST=myserver ./scripts/ssh-reverse-tunnel.sh status

# Or forward directly to a host HTTP proxy port (dynamic WSL2 gateway resolution)
TUNNEL_REMOTE_HOST=myserver TUNNEL_MODE=host-port TUNNEL_HOST_PROXY_PORT=7897 \
  ./scripts/ssh-reverse-tunnel.sh start
```

See [`SKILL.md`](./SKILL.md) for the full step-by-step setup and remote `~/.bashrc` configuration.

## License

MIT
