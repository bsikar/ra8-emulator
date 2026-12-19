import { ErrorCode, RpcCallError } from 'ra8-rpc-client';

const ACTIVE_WS_KEY = 'ra8.activeWsUrl.v1';
const ACTIVE_OBSERVE_KEY = 'ra8.activeObserveOnly.v1';

const EXPECTED_REFUSAL_CODES = new Set<number>([
  ErrorCode.UnknownMethod,
  ErrorCode.AppRefused,
  ErrorCode.AppNoCore,
  ErrorCode.AppHistory,
  ErrorCode.AppNoSession,
]);

export function isExpectedRefusal(err: unknown): boolean {
  if (err instanceof RpcCallError) return EXPECTED_REFUSAL_CODES.has(err.code);
  const msg = err instanceof Error ? err.message : String(err);
  if (/\bcode (1|256|257|259|260)\b/.test(msg)) return true;
  const lower = msg.toLowerCase();
  return (
    lower.includes('unknownmethod') ||
    lower.includes('unknown method') ||
    lower.includes('method not found') ||
    lower.includes('not supported') ||
    lower.includes('unsupported') ||
    lower.includes('not implemented') ||
    lower.includes('unimplemented') ||
    lower.includes('apprefused') ||
    lower.includes('appnocore') ||
    lower.includes('apphistory') ||
    lower.includes('appnosession')
  );
}

export function isLoopbackHost(hostname: string): boolean {
  const h = hostname.toLowerCase();
  return h === 'localhost' || h === '127.0.0.1' || h === '::1' || h === '[::1]';
}

export function checkMixedContentBlock(url: string, pageProtocol?: string): string | null {
  const proto = pageProtocol ?? (typeof window !== 'undefined' ? window.location.protocol : 'http:');
  if (proto !== 'https:') return null;
  try {
    const parsed = new URL(url.trim());
    if (parsed.protocol === 'ws:' && !isLoopbackHost(parsed.hostname)) {
      return `Blocked by HTTPS Mixed Content: browsers block ws:// to ${parsed.hostname} from an https:// PWA. Use wss:// (via Caddy, nginx, or Tailscale Serve) or an SSH tunnel to 127.0.0.1.`;
    }
  } catch (err) {
    void err;
  }
  return null;
}

export function computeReconnectDelayMs(attempt: number): number {
  const base = Math.min(30_000, 1000 * Math.pow(2, Math.max(0, Math.min(attempt, 5))));
  const jitter = Math.round(Math.random() * 400);
  return base + jitter;
}

export function formatRpcConnectionError(url: string, err: unknown): string {
  const mixed = checkMixedContentBlock(url);
  if (mixed) return mixed;
  const raw = err instanceof Error ? err.message : String(err);
  const cleaned = raw.replace(/\s*\[object Event\]/gi, '').trim();
  if (/handshake timed out/i.test(cleaned)) {
    return `Connection handshake timed out at ${url}. Another browser tab or CLI client may already be attached to this single-client daemon — disconnect the other client or start a second daemon on another port.`;
  }
  if (!cleaned || /^websocket(?: connection)? error(?::|\s*\(endpoint unreachable or refused\))?$/i.test(cleaned)) {
    return `Backend unreachable at ${url}. Start the emulator with: ra8_emulator serve --listen tcp:127.0.0.1:4567 --workspace <dir>`;
  }
  return `Backend unreachable at ${url}: ${cleaned}`;
}

export function loadActiveSessionWsUrl(): string | null {
  if (typeof sessionStorage === 'undefined') return null;
  try {
    return sessionStorage.getItem(ACTIVE_WS_KEY);
  } catch (err) {
    void err;
    return null;
  }
}

export function saveActiveSessionWsUrl(url: string, observeOnly = false): void {
  if (typeof sessionStorage === 'undefined') return;
  try {
    sessionStorage.setItem(ACTIVE_WS_KEY, url);
    sessionStorage.setItem(ACTIVE_OBSERVE_KEY, observeOnly ? '1' : '0');
  } catch (err) {
    void err;
  }
}

export function loadActiveSessionObserve(): boolean {
  if (typeof sessionStorage === 'undefined') return false;
  try {
    return sessionStorage.getItem(ACTIVE_OBSERVE_KEY) === '1';
  } catch (err) {
    void err;
    return false;
  }
}

export function clearActiveSessionWsUrl(): void {
  if (typeof sessionStorage === 'undefined') return;
  try {
    sessionStorage.removeItem(ACTIVE_WS_KEY);
    sessionStorage.removeItem(ACTIVE_OBSERVE_KEY);
  } catch (err) {
    void err;
  }
}
