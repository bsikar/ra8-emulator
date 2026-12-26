# Hosting `ra8_emulator serve --mcp-http` (Mode 3 Streamable HTTP)

`ra8_emulator serve --mcp-http` exposes the curated RA8 MCP `2025-06-18` engine over
Streamable HTTP (`POST`/`GET`/`DELETE /mcp`) with RFC 9728 OAuth 2.1 Protected Resource
Metadata (`GET /.well-known/oauth-protected-resource`) and Cloudflare-safe SSE keepalives.

## Security Defaults

- **Fail-closed non-loopback bind:** Binding any non-loopback address without `--jwks-url`,
  `--jwks-file`, `--auth-policy`, or `--token` exits immediately with status `2`.
- **Header-only Bearer auth:** Query-string `?token=...` is always rejected with `400 Bad Request`.
- **Host / Origin / Sec-Fetch-Site checks:** `Origin: null` and `Sec-Fetch-Site: cross-site`
  are rejected with `403 Forbidden`; unexpected `Host` values return `421 Misdirected Request`.
- **Remote filesystem isolation:** Hosted Mode 3 sessions do not mount a host filesystem jail;
  firmware images are supplied via `--mcp-http [firmware.elf]` at startup or chunked base64 upload.
- **Capability ceiling:** Remote JWT scopes (`ra8:mcp:read`, `ra8:mcp:analyst`, `ra8:mcp:debug`)
  are always intersected with `mcp_hard_ceiling` (default posture: `mcp_analyst`). Host shell,
  workspace, build, and custodian tools are physically uncompiled in the MCP module.

## Reference 1: Tailscale Serve (Private Mesh TLS)

Bind `ra8_emulator` to loopback and terminate mesh TLS with Tailscale Serve:

```bash
ra8_emulator serve --mcp-http \
  --bind 127.0.0.1 --port 8765 \
  --public-url https://ra8-emu.example.ts.net/mcp \
  --auth-policy /etc/ra8-mcp/policy.json \
  --sse-keepalive-ms 20000 \
  --max-sessions 16
```

```bash
tailscale serve --bg --https=443 http://127.0.0.1:8765
```

## Reference 2: Caddy + Cloudflare Proxy (`mcp.example.com`) + Authentik OAuth 2.1 JWKS

Cloudflare's orange-cloud proxy enforces a `100s` idle read timeout on proxied responses.
`ra8_emulator serve --mcp-http` emits `Cache-Control: no-cache`, `X-Accel-Buffering: no`,
and `: keepalive\n\n` SSE comments every `20s` (`--sse-keepalive-ms 20000`) to keep long-lived
`GET /mcp` streams open without buffering.

### 1. Run `ra8_emulator serve --mcp-http`

```bash
ra8_emulator serve --mcp-http \
  --bind 127.0.0.1 --port 8765 \
  --public-url https://mcp.example.com/mcp \
  --allow-host mcp.example.com \
  --allow-origin https://mcp.example.com \
  --jwks-url https://auth.example.com/application/o/ra8-mcp/jwks/ \
  --issuer https://auth.example.com/application/o/ra8-mcp/ \
  --audience https://mcp.example.com/mcp \
  --sse-keepalive-ms 20000 \
  --max-sessions 32 \
  --session-ttl-ms 900000 \
  --rate-limit-per-min 120
```

### 2. Caddyfile (zero-buffering SSE reverse proxy)

```caddyfile
mcp.example.com {
    reverse_proxy 127.0.0.1:8765 {
        flush_interval -1
        header_up Host {http.request.host}
    }
}
```

### 3. Policy File Format (`--auth-policy policy.json`)

```json
{
  "tokens": [
    {
      "principal": "ci-analyst",
      "sha256": "<64-hex-sha256-of-bearer-token>",
      "role": "mcp_analyst"
    }
  ]
}
```
