---
name: ssh-reverse-proxy-tunnel
description: >-
  Set up, migrate, or troubleshoot an SSH reverse proxy tunnel from a jump host
  (Windows/WSL2, Linux, or macOS with local proxy/TUN) to an offline remote
  Linux server so multiple terminals can SSH in and run AI CLIs (`agy` /
  Antigravity CLI and `codex` / OpenAI Codex CLI) without per-client proxy
  configuration or shared OAuth tokens. Use when the user asks to configure
  reverse SSH proxy tunneling, migrate an offline server to single-jump-host
  access, or debug remote `agy` / `codex` proxy, geo-location (400 /
  LOCATION_NOT_ELIGIBLE / unsupported_country_region_territory / 403), headless
  OAuth login, EOF, or startup auth-timeout issues.
---

# SSH Reverse Proxy Tunnel for Offline Remote Servers (`agy` & `codex`)

Establish a **"single jump host reverse tunnel + zero-config multi-terminal access + standalone server authentication"** architecture for an offline Linux server, supporting both **Antigravity CLI (`agy`)** and **OpenAI Codex CLI (`codex`)** (as well as general HTTPS/WSS tools).

## Target Architecture

```text
[Any Terminal B/C] --(plain ssh)--> [Offline Server: 127.0.0.1:17890]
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

Key design principles:
1. **Single jump host**: Only Computer A maintains the persistent reverse tunnel; Computer B/C simply run `ssh user@server`.
2. **1:1 routing parity (`local-tun` mode)**: On WSL2 where Windows TUN (`198.18.0.x`) is active, tunneling through [local-tun-proxy.py](./scripts/local-tun-proxy.py) ensures remote traffic uses the exact same TUN path and exit IP as local tools—supporting HTTP/2, SSE, and WebSockets (`wss://`) transparently via raw TCP `CONNECT`.
3. **Standalone remote auth**: Never copy/share OAuth Refresh Tokens (`~/.gemini/antigravity-cli/antigravity-oauth-token` or `~/.codex/auth.json`) across machines; authorize once on the remote server through the tunnel.
4. **Idempotent remote auto-proxy**: Remote `~/.bashrc` probes `/dev/tcp/127.0.0.1/<port>` on login, exporting HTTP(S) proxy vars and unsetting `all_proxy`/`ALL_PROXY` only when the tunnel is up.

> **Note when running this skill from Windows Codex**: Run Linux/WSL2 commands below inside WSL (`wsl bash -lc "..."`), or if maintaining the tunnel directly from Windows OpenSSH without WSL, use `ssh -N -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -R 127.0.0.1:17890:127.0.0.1:<local_proxy_port> <user>@<server_ip>`.

---

## Step-by-Step Workflow

### 1. Probe Jump Host Environment & Proxy Path

Identify OS/WSL2 networking, active proxy ports, TUN behavior, and **exit IP consistency**:

```bash
hostname; uname -a
ip route show default
# Check whether OS direct traffic works (TUN active) and whether exit IP rotates
for i in 1 2 3 4 5; do curl -sS --max-time 5 --noproxy '*' https://api.ipify.org; echo ""; done
# If testing a host proxy port (e.g., WSL2 gateway:7897), check exit IP stability too:
GW=$(ip route show default | awk '{print $3; exit}')
for i in 1 2 3 4 5; do curl -sS --max-time 5 -x "http://${GW}:7897" https://api.ipify.org; echo ""; done
```

Verify target API reachability through the chosen path (replace `--noproxy '*'` with `-x ...` if testing `host-port` mode):
```bash
# For Antigravity CLI (agy):
curl -sS -X POST -H "Content-Type: application/json" -d '{}' -o /dev/null \
  -w "agy loadCodeAssist: code=%{http_code} h=%{http_version} t=%{time_total}s\n" \
  --max-time 10 --noproxy '*' https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist
curl -sS -o /dev/null \
  -w "agy oauth2: code=%{http_code} h=%{http_version} t=%{time_total}s\n" \
  --max-time 10 --noproxy '*' https://oauth2.googleapis.com/token

# For OpenAI Codex CLI (codex):
curl -sS -o /dev/null \
  -w "codex api.openai.com: code=%{http_code} h=%{http_version} t=%{time_total}s\n" \
  --max-time 10 --noproxy '*' https://api.openai.com/v1/models
curl -sS -o /dev/null \
  -w "codex auth.openai.com: code=%{http_code} h=%{http_version} t=%{time_total}s\n" \
  --max-time 10 --noproxy '*' https://auth.openai.com/.well-known/openid-configuration
curl -sS -o /dev/null \
  -w "codex chatgpt.com: code=%{http_code} h=%{http_version} t=%{time_total}s\n" \
  --max-time 10 --noproxy '*' https://chatgpt.com/
```
Expected: HTTP `200`/`401`/`404` (reachable, TLS OK, no `EOF`, no geo-block `403`) and a **fixed, non-rotating** exit IP in a supported region (US/JP/SG/TW — **not** CN or HK).

> **Decision rule**:
> - If direct OS traffic succeeds with a clean fixed exit IP (TUN active) → use **`local-tun` mode** (default in [ssh-reverse-tunnel.sh](./scripts/ssh-reverse-tunnel.sh)).
> - If direct traffic is blocked and only an HTTP proxy port works (e.g. `127.0.0.1:7890` or `<WSL_GW>:7897`) → use **`host-port` mode** with dynamic gateway resolution.

---

### 2. Verify LAN SSH Reachability & Configure Passwordless Login

1. **Test SSH reachability** (catches TUN hijacking LAN IPs):
   ```bash
   ssh -o BatchMode=yes -o ConnectTimeout=5 -v <user>@<server_ip> true
   ```
   If `ping` works (~1–5ms) but SSH hangs at `Connection timed out during banner exchange` or immediately closes, see [Troubleshooting](./references/troubleshooting.md#1-ssh-times-out-during-banner-exchange-while-ping-works).

2. **Generate dedicated passphrase-less key** (if none exists) and copy to server:
   ```bash
   ssh-keygen -t ed25519 -N "" -C "$(whoami)@$(hostname)-reverse-tunnel" -f ~/.ssh/id_ed25519
   ssh-copy-id -i ~/.ssh/id_ed25519.pub <user>@<server_ip>
   ```

3. **Add SSH host alias** in `~/.ssh/config` (`chmod 600 ~/.ssh/config`):
   ```sshconfig
   Host <alias>
       HostName <server_ip>
       Port 22
       User <user>
       IdentityFile ~/.ssh/id_ed25519
       IdentitiesOnly yes
       ServerAliveInterval 15
       ServerAliveCountMax 3
       TCPKeepAlive yes
   ```

---

### 3. Deploy Keepalive Auto-Reconnect Tunnel on Jump Host

Copy the reusable helper scripts from this skill's `scripts/` directory to `~/.local/bin/` and make them executable:

- [local-tun-proxy.py](./scripts/local-tun-proxy.py): Lightweight Python 3 `asyncio` HTTP/HTTPS `CONNECT` forward proxy (`127.0.0.1:17891`, `TCP_NODELAY` + `SO_KEEPALIVE`, supports HTTP/2, SSE, and WebSockets, zero external dependencies).
- [ssh-reverse-tunnel.sh](./scripts/ssh-reverse-tunnel.sh): Detached (`setsid`) auto-reconnecting supervisor supporting `start | stop | restart | status | run | logs`.

Configure via environment variables (or wrap in `~/.bashrc` aliases):

```bash
# Example: local-tun mode (default, recommended when TUN is active)
export TUNNEL_REMOTE_HOST="<alias>"       # SSH Host alias from ~/.ssh/config
export TUNNEL_REMOTE_PORT="17890"         # Port opened on remote 127.0.0.1
export TUNNEL_MODE="local-tun"            # "local-tun" or "host-port"
export TUNNEL_LOCAL_PROXY_PORT="17891"    # Local asyncio proxy bind port

# Example: host-port mode (when using host HTTP proxy directly without TUN)
# export TUNNEL_MODE="host-port"
# export TUNNEL_HOST_PROXY_PORT="7897"    # Gateway IP auto-detected via `ip route`

ssh-reverse-tunnel.sh start
ssh-reverse-tunnel.sh status
```

Recommended `~/.bashrc` convenience aliases on the jump host:
```bash
alias tunnel-start='TUNNEL_REMOTE_HOST=<alias> ~/.local/bin/ssh-reverse-tunnel.sh start'
alias tunnel-stop='TUNNEL_REMOTE_HOST=<alias> ~/.local/bin/ssh-reverse-tunnel.sh stop'
alias tunnel-restart='TUNNEL_REMOTE_HOST=<alias> ~/.local/bin/ssh-reverse-tunnel.sh restart'
alias tunnel-status='TUNNEL_REMOTE_HOST=<alias> ~/.local/bin/ssh-reverse-tunnel.sh status'
alias tunnel-logs='TUNNEL_REMOTE_HOST=<alias> ~/.local/bin/ssh-reverse-tunnel.sh logs'
```

---

### 4. Configure Idempotent Auto-Proxy on Remote Server

Ensure the remote server's `~/.bashrc` includes an idempotent proxy probe (safe when tunnel is down, cleans conflicting `all_proxy`/`ALL_PROXY` for both Go `agy` and Rust `codex`):

```bash
# Reverse SSH tunnel auto-proxy (for agy, codex, pip, git, etc.)
enable_tunnel_proxy() {
    unset all_proxy ALL_PROXY
    export http_proxy="http://127.0.0.1:17890"
    export https_proxy="http://127.0.0.1:17890"
    export HTTP_PROXY="http://127.0.0.1:17890"
    export HTTPS_PROXY="http://127.0.0.1:17890"
    export no_proxy="localhost,127.0.0.1"
    export NO_PROXY="localhost,127.0.0.1"
}
if (echo > /dev/tcp/127.0.0.1/17890) >/dev/null 2>&1; then
    enable_tunnel_proxy
fi
```
*(If the server already uses `enable_agy_proxy`, keep the name or alias it to avoid breaking existing scripts, and make sure `unset all_proxy ALL_PROXY` is included.)*

Verify that interactive **login** shells (`ssh user@server`) actually load `~/.bashrc` via `~/.profile`:
```bash
ssh <alias> 'bash -lic "env | grep -i proxy | sort; which agy codex 2>/dev/null || true"'
```

---

### 5. Validate End-to-End & Complete Standalone Auth

#### 5.1 Verify Remote HTTPS & Fixed Exit IP (No `curl` Required)

```bash
ssh <alias> 'bash -lic '\''python3 - << "PY"
import urllib.request, urllib.error
for i in range(5):
    print("exit_ip:", urllib.request.urlopen("https://api.ipify.org", timeout=10).read().decode().strip())
for url in [
    "https://oauth2.googleapis.com/token",
    "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
    "https://api.openai.com/v1/models",
    "https://auth.openai.com/.well-known/openid-configuration",
]:
    try:
        r = urllib.request.urlopen(url, timeout=10)
        print(url, "->", r.status)
    except urllib.error.HTTPError as e:
        print(url, "-> HTTP", e.code)
PY
'\'''
```
Confirm: All 5 `exit_ip` values match a clean non-CN/non-HK region, and required endpoints return HTTP `200`/`401`/`404` without `EOF`.

#### 5.2 Standalone Server Auth & Smoke Tests

**For Antigravity CLI (`agy`)**:
- Auth: If migrating from an old shared token, back up and remove `~/.gemini/antigravity-cli/antigravity-oauth-token`, then run `agy` interactively on the server to complete standalone OAuth once.
- Multi-process smoke test (catches rotating-IP connection pinning):
  ```bash
  ssh <alias> 'bash -lic '\''
  for i in 1 2 3; do timeout 30 agy -p "Reply with exactly: OK_$i"; done
  for f in $(ls -t ~/.gemini/antigravity-cli/log/cli-*.log | head -n 3); do
    echo "LOG: $f"
    grep -E "LOCATION_NOT_ELIGIBLE|FAILED_PRECONDITION|EOF|timed out" "$f" | tail -n 5 || echo "  clean"
  done
  '\'''
  ```

**For OpenAI Codex CLI (`codex`)**:
- Auth (choose one; never sync `~/.codex/auth.json` across machines):
  - **ChatGPT OAuth via Device Flow (recommended for headless SSH)**:
    ```bash
    codex login --device-auth
    ```
    Open the displayed verification URL on any local browser and enter the one-time code; credentials are stored exclusively on the server in `~/.codex/auth.json`.
  - **ChatGPT OAuth via localhost callback (if device auth is unavailable)**:
    From your local machine, connect with temporary local port forwarding for the OAuth callback port (`1455`):
    ```bash
    ssh -L 1455:127.0.0.1:1455 <alias>
    # Inside the remote shell:
    codex login
    ```
    Open the printed OAuth URL in your local browser; the redirect to `http://localhost:1455/auth/callback` forwards straight to `codex` on the server.
  - **API Key mode**:
    ```bash
    printenv OPENAI_API_KEY | codex login --with-api-key
    ```
- Smoke test:
  ```bash
  ssh <alias> 'bash -lic '\''codex login status && timeout 45 codex exec "Reply with exactly: CODEX_OK"'\'''
  ```

---

## Troubleshooting

For detailed diagnostics and fixes—including TUN LAN interception, geo-location errors (`400` / `LOCATION_NOT_ELIGIBLE` / `unsupported_country_region_territory` / Cloudflare `403`), Codex headless login & WebSocket proxy issues, false "logged out" prompts after idle expiry, and `GODEBUG=http2client=0` caveats—read [references/troubleshooting.md](./references/troubleshooting.md).
