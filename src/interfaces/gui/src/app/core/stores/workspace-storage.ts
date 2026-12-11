import { DEFAULT_RPC_URL } from 'ra8-rpc-client';

export interface RecentWorkspaceEntry {
  id: string;
  name: string;
  path: string;
  wsUrl: string;
  pinned: boolean;
  lastOpenedIso: string;
  targetModel?: string;
  archSummary?: string;
  modeLabel?: string;
  artifactSummary?: string;
  checkpointCount?: number;
  entryAddress?: string;
}

export const RECENT_WORKSPACES_KEY = 'ra8.recentWorkspaces.v1';
export const SAVED_HOSTS_KEY = 'ra8.savedHosts.v1';

export function loadWorkspaceStorage<T>(
  key: string,
  fallback: T,
  onError: (msg: string) => void
): T {
  if (typeof localStorage === 'undefined') return fallback;
  try {
    const raw = localStorage.getItem(key);
    if (!raw) return fallback;
    const parsed: unknown = JSON.parse(raw);
    if (Array.isArray(fallback)) {
      if (!Array.isArray(parsed)) return fallback;
      if (key === RECENT_WORKSPACES_KEY) {
        return parsed.filter(
          (x): x is RecentWorkspaceEntry =>
            Boolean(x) && typeof x === 'object' && typeof (x as RecentWorkspaceEntry).id === 'string' && typeof (x as RecentWorkspaceEntry).name === 'string' && typeof (x as RecentWorkspaceEntry).wsUrl === 'string'
        ) as unknown as T;
      }
      if (key === SAVED_HOSTS_KEY) {
        return parsed.filter((x): x is string => typeof x === 'string' && x.trim().length > 0) as unknown as T;
      }
    }
    return parsed as T;
  } catch (err) {
    onError(`Storage read error (${key}): ${err instanceof Error ? err.message : String(err)}`);
    return fallback;
  }
}

export function saveWorkspaceStorage(
  key: string,
  value: unknown,
  onError: (msg: string) => void
): void {
  if (typeof localStorage === 'undefined') return;
  try {
    localStorage.setItem(key, JSON.stringify(value));
  } catch (err) {
    onError(`Storage write error (${key}): ${err instanceof Error ? err.message : String(err)}`);
  }
}

export function defaultSavedHosts(): string[] {
  return [DEFAULT_RPC_URL];
}
