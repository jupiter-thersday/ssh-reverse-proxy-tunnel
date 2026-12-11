# Troubleshooting Guide: SSH Reverse Proxy Tunnel (`agy` & `codex`)

Battle-tested diagnostics and fixes for common failure modes when tunneling an offline Linux server through a Windows/WSL2 (or Linux/macOS) jump host.

---

## 1. SSH Times Out During Banner Exchange While `ping` Works

**Symptom**
- `ping <server_ip>` succeeds with LAN latency (~1–5ms).
- `ssh -v <user>@<server_ip>` logs `Connection established` immediately, then fails with `Connection timed out during banner exchange` or `kex_exchange_identification: Connection closed by remote host`.

**Diagnostic Proof (1-second TUN hijack test)**
Test TCP connect to port `22` AND a guaranteed closed port (e.g. `54321`) on `<server_ip>`:
```bash
python3 -c '
import socket, time
for p in [22, 54321]:
    t0 = time.time(); s = socket.socket(); s.settimeout(2)
    try:
        s.connect(("<server_ip>", p))
        print(p, f"CONNECTED in {(time.time()-t0)*1000:.1f}ms")
    except Exception as e:
        print(p, "err:", e)
    finally: s.close()
'
```
If **both** port `22` and closed port `54321` return `CONNECTED` in `<1ms` (faster than LAN ping RTT) and then time out on `recv`, the host's proxy **TUN virtual adapter** is spoofing TCP SYN-ACK and hijacking private LAN CIDRs (`172.16.0.0/12`, `10.0.0.0/8`, `192.168.0.0/16`) to an overseas proxy node.

**Fix**
- Switch the host proxy client from **Global** to **Rule** mode with private LAN ranges (`172.16.0.0/12`, `192.168.0.0/16`, `10.0.0.0/8`) set to `DIRECT` / added to TUN excluded routes; OR
- Disable TUN mode (if using `host-port` mode with Allow LAN enabled).

---

## 2. Geo-Location Errors (`400`, `LOCATION_NOT_ELIGIBLE`, `unsupported_country_region_territory`, `403`) or Two CLI Sessions Behaving Differently

**Symptom**
- `agy`: `FAILED_PRECONDITION (code 400): User location is not supported for the API use.` or `LOCATION_NOT_ELIGIBLE (Detected location: CN)`.
- `codex`: `403 Forbidden` (`unsupported_country_region_territory`) or Cloudflare challenge/block on `api.openai.com` / `chatgpt.com` / `auth.openai.com`.
- Paradoxically:
  - Local CLI on the jump host works fine, AND/OR
  - Opening two CLI processes on the **same** remote server causes one to work continuously while the other fails on every single message.

**Root Causes**
1. **Mismatched exit path between TUN and host HTTP proxy port**: Local WSL2 CLI (with no `http_proxy` set) uses the Windows **TUN** interface (`198.18.0.x`), whereas an SSH tunnel pointing at `<gateway_ip>:7897` uses the proxy's mixed port—which may route through a completely different proxy group or exit IP.
2. **Rotating / load-balanced exit IPs + persistent connection pinning**: Test `api.ipify.org` 5 times through the proxy. If the exit IP alternates (e.g., 50% clean US IP, 50% CN-geolocated datacenter IP such as PoloCloud or HK), each CLI process opens a persistent HTTP/2 or WebSocket connection on startup and reuses it:
   - Process A draws the clean IP → works indefinitely.
   - Process B draws the CN/HK-flagged IP → fails every request until restarted.

**Fix**
- Switch the tunnel to **`local-tun` mode** (`scripts/local-tun-proxy.py` on `127.0.0.1:17891`), so remote traffic uses the jump host's exact TUN path (`198.18.0.x`) 1:1 with local CLI.
- Ensure the upstream proxy rules for `*.googleapis.com`, `*.openai.com`, and `chatgpt.com` point to a **single fixed node** in a supported region (US/JP/SG/TW)—disable load-balancing/round-robin and avoid HK or CN-geolocated IP blocks.
- Restart any already-running remote CLI process so it drops cached geo flags and old TCP connections.

---

## 3. Codex CLI-Specific Headless & Proxy Issues

### 3.1 `codex login` Tries to Open Browser / Callback `localhost:1455` Fails on SSH
- **Preferred fix**: Use device code authentication—no localhost callback or browser on the server is needed:
  ```bash
  codex login --device-auth
  ```
- **Alternative (localhost callback)**: Forward port `1455` temporarily during login (`ssh -L 1455:127.0.0.1:1455 <alias>`), run `codex login`, and complete the OAuth flow in your local browser.

### 3.2 Codex CLI Fails with Proxy Scheme / WebSocket (`wss://`) / `all_proxy` Errors
- Codex CLI (Rust `reqwest` / `tokio-tungstenite`) honors `HTTP_PROXY` / `HTTPS_PROXY`, but an inherited `all_proxy=socks5://...` or `ALL_PROXY=...` can break HTTP `CONNECT` tunneling or WebSocket upgrades (`wss://api.openai.com/...` / `chatgpt.com`).
- **Fix**: Ensure `enable_tunnel_proxy` runs `unset all_proxy ALL_PROXY` and exports `http://127.0.0.1:17890` for `http_proxy`, `https_proxy`, `HTTP_PROXY`, and `HTTPS_PROXY`.
- `scripts/local-tun-proxy.py` tunnels raw TCP bytes after `HTTP/1.1 200 Connection Established` with `TCP_NODELAY`, so HTTPS, HTTP/2, SSE, and `wss://` WebSockets all pass through cleanly.

### 3.3 Codex CLI OAuth Token Conflicts Across Machines
- Do **not** copy `~/.codex/auth.json` between your jump host and offline server if both use ChatGPT OAuth—refresh token rotation can invalidate the other machine's session. Authenticate once directly on the offline server through the tunnel.

---

## 4. `agy` Prompts "You are not logged into Antigravity" After Being Idle >1 Hour

**Symptom**
- After the server is idle for >1 hour, launching `agy` shows an unauthenticated / login-required state even though no other machine shares the Refresh Token.

**Diagnostic Check**
```bash
grep -nE "keyringAuth|token refresh|oauth2|timed out|EOF" ~/.gemini/antigravity-cli/cli.log | tail -n 20
```
Look for:
- `keyringAuth: loaded token, expiry=... expired=true` (normal after 1h idle)
- `keyringAuth: timed out after 10s, skipping keyring auth`
- `keyringAuth: token validation failed due to network error (token may still be valid): Post "https://oauth2.googleapis.com/token": EOF` (or `net/http: TLS handshake timeout`)

**Root Cause**
The OAuth Refresh Token is **NOT lost or revoked**. When the 1-hour Access Token expires while idle, `agy` enforces a 10-second timeout to refresh it via `oauth2.googleapis.com` at startup. If the upstream proxy node stalls or drops that startup TLS handshake, `agy` falls back to the "not logged in" UI for that session.

**Fix**
- **Do NOT immediately wipe tokens or re-run OAuth.**
- Verify tunnel status (`tunnel-status`), then exit `agy` and re-run `agy` (or run `agy usage` once to trigger automatic refresh).
- If `TLS handshake timeout` / `EOF` happens frequently, switch the jump host's proxy software to a more stable upstream node.

---

## 5. `GODEBUG=http2client=0` Caveat for `EOF` (`agy`)

- Under an SSH reverse tunnel + fluctuating upstream proxy node, setting `GODEBUG=http2client=0` forces Go `net/http` to open **many concurrent new TCP/TLS connections** instead of multiplexing over one connection—which can **increase** `EOF` failures on `loadCodeAssist`, `aicode.googleapis.com`, and `streamGenerateContent`.
- **Recommendation**: Keep default HTTP/2 enabled unless A/B testing on your specific proxy proves `GODEBUG=http2client=0` is more reliable.

---

## 6. WSL2-Specific Pitfalls

- **NAT Gateway IP changes across Windows reboots**: In WSL2 NAT mode, never hardcode `172.x.y.1`. Always resolve dynamically via `ip route show default | awk '{print $3; exit}'` (or use `local-tun` mode on `127.0.0.1:17891`).
- **Windows `.exe` interop hanging**: In non-TTY subshells, `powershell.exe` / `reg.exe` / `netstat.exe` may hang. Prefer native Linux probes (`ip route`, `ss -tlnp`, Python `socket` port scans).
- **Python 3.8 compatibility on Ubuntu 20.04**: Include `from __future__ import annotations` when using PEP 585 type hints (`tuple[str, int]`).
- **Remote login shell vs non-login shell**: Verify interactive login shells (`bash -lic`) source `~/.bashrc` via `~/.profile` (a `~/.bash_profile` that does not source `~/.bashrc` will silently skip the auto-proxy hook).
