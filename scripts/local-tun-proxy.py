#!/usr/bin/env python3
"""Lightweight asyncio HTTP/HTTPS CONNECT forward proxy for SSH reverse tunnels.

Binds to loopback (default 127.0.0.1:17891) on the jump host and forwards
outbound traffic using the jump host's native OS/TUN network stack so remote
clients share the exact same routing and exit IP as local tools.
"""

from __future__ import annotations

import asyncio
import os
import signal
import socket
import sys
from urllib.parse import urlsplit

LISTEN_HOST = os.environ.get("TUNNEL_LOCAL_PROXY_BIND", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("TUNNEL_LOCAL_PROXY_PORT", "17891"))
CONNECT_TIMEOUT = float(os.environ.get("TUNNEL_PROXY_CONNECT_TIMEOUT", "15.0"))
BUF_SIZE = 65536


def configure_socket(writer: asyncio.StreamWriter) -> None:
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        except OSError:
            pass


async def pipe(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            data = await reader.read(BUF_SIZE)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionResetError, BrokenPipeError, asyncio.CancelledError, OSError):
        pass
    finally:
        try:
            if writer.can_write_eof():
                writer.write_eof()
        except OSError:
            pass


def parse_host_port(authority: str, default_port: int) -> tuple[str, int]:
    authority = authority.strip()
    if authority.startswith("["):
        end = authority.find("]")
        if end == -1:
            raise ValueError(f"Invalid IPv6 authority: {authority}")
        host = authority[1:end]
        rest = authority[end + 1 :]
        port = int(rest[1:]) if rest.startswith(":") else default_port
        return host, port
    if ":" in authority:
        host, port_s = authority.rsplit(":", 1)
        return host, int(port_s)
    return authority, default_port


async def handle_client(
    client_reader: asyncio.StreamReader, client_writer: asyncio.StreamWriter
) -> None:
    upstream_writer = None
    configure_socket(client_writer)
    try:
        header_bytes = await asyncio.wait_for(
            client_reader.readuntil(b"\r\n\r\n"), timeout=15.0
        )
    except Exception:
        client_writer.close()
        return

    try:
        lines = header_bytes.decode("iso-8859-1").split("\r\n")
        parts = lines[0].split(" ", 2)
        if len(parts) != 3:
            client_writer.write(b"HTTP/1.1 400 Bad Request\r\n\r\n")
            await client_writer.drain()
            client_writer.close()
            return

        method, target, version = parts

        if method.upper() == "CONNECT":
            host, port = parse_host_port(target, 443)
            upstream_reader, upstream_writer = await asyncio.wait_for(
                asyncio.open_connection(host, port), timeout=CONNECT_TIMEOUT
            )
            configure_socket(upstream_writer)
            client_writer.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            await client_writer.drain()
        else:
            parsed = urlsplit(target)
            if parsed.hostname:
                host = parsed.hostname
                port = parsed.port or (443 if parsed.scheme == "https" else 80)
                path = parsed.path or "/"
                if parsed.query:
                    path += "?" + parsed.query
            else:
                host_hdr = ""
                for line in lines[1:]:
                    if line.lower().startswith("host:"):
                        host_hdr = line.split(":", 1)[1].strip()
                        break
                if not host_hdr:
                    client_writer.write(b"HTTP/1.1 400 Bad Request\r\n\r\n")
                    await client_writer.drain()
                    client_writer.close()
                    return
                host, port = parse_host_port(host_hdr, 80)
                path = target

            upstream_reader, upstream_writer = await asyncio.wait_for(
                asyncio.open_connection(host, port), timeout=CONNECT_TIMEOUT
            )
            configure_socket(upstream_writer)

            out_lines = [f"{method} {path} {version}"]
            for line in lines[1:]:
                if not line:
                    continue
                low = line.lower()
                if low.startswith("proxy-connection:") or low.startswith(
                    "proxy-authorization:"
                ):
                    continue
                out_lines.append(line)
            upstream_writer.write(("\r\n".join(out_lines) + "\r\n\r\n").encode("iso-8859-1"))
            await upstream_writer.drain()

        t1 = asyncio.create_task(pipe(client_reader, upstream_writer))
        t2 = asyncio.create_task(pipe(upstream_reader, client_writer))
        await asyncio.gather(t1, t2, return_exceptions=True)
    except Exception:
        if upstream_writer is None:
            try:
                client_writer.write(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
                await client_writer.drain()
            except OSError:
                pass
    finally:
        if upstream_writer is not None:
            try:
                upstream_writer.close()
                await upstream_writer.wait_closed()
            except Exception:
                pass
        try:
            client_writer.close()
            await client_writer.wait_closed()
        except Exception:
            pass


async def main() -> None:
    server = await asyncio.start_server(handle_client, LISTEN_HOST, LISTEN_PORT)
    stop_event = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, stop_event.set)
        except NotImplementedError:
            pass
    async with server:
        await stop_event.wait()


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        sys.exit(0)
