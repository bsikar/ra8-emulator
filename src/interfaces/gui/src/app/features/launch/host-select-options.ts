import { DEFAULT_RPC_URL } from 'ra8-rpc-client';
import type { SavedHostProfile } from '../../core/stores/remote-hosts.types';

export interface HostSelectOption {
  value: string;
  label: string;
}

/** Build deduplicated host preset dropdown options including the active connected endpoint. */
export function buildHostSelectOptions(
  connected: boolean,
  activeServerUrl: string,
  profiles: readonly SavedHostProfile[]
): HostSelectOption[] {
  const options: HostSelectOption[] = [];
  const seen = new Set<string>();
  const activeClean = activeServerUrl.trim();

  if (connected && activeClean) {
    const matched = profiles.find((p) => p.wsUrl === activeClean);
    const label = matched
      ? `${matched.name} (${activeClean}) · Active`
      : `Active (${activeClean})`;
    options.push({ value: activeClean, label });
    seen.add(activeClean);
  }

  if (!seen.has(DEFAULT_RPC_URL)) {
    options.push({ value: DEFAULT_RPC_URL, label: `Local (${DEFAULT_RPC_URL})` });
    seen.add(DEFAULT_RPC_URL);
  }

  for (const profile of profiles) {
    if (seen.has(profile.wsUrl)) continue;
    options.push({ value: profile.wsUrl, label: `${profile.name} (${profile.endpointUrl})` });
    seen.add(profile.wsUrl);
  }

  return options;
}

/** Return the matching dropdown value for `currentUrl`, or empty string if custom. */
export function resolveSelectedHostValue(
  currentUrl: string,
  options: readonly HostSelectOption[]
): string {
  const clean = currentUrl.trim();
  if (!clean) return '';
  return options.some((opt) => opt.value === clean) ? clean : '';
}
