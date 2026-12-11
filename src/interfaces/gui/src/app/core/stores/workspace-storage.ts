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
    return raw ? (JSON.parse(raw) as T) : fallback;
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
