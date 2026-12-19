/** Parses human-readable extension keybindings (`Ctrl+Alt+S`, `Cmd+Shift+K`) into `ShortcutChord`. */

import type { ShortcutChord } from '../../shell/command-mode.store';

export function parseExtensionKeybinding(raw?: string): ShortcutChord | undefined {
  if (!raw) return undefined;
  const parts = raw
    .split('+')
    .map((p) => p.trim())
    .filter((p) => p.length > 0);
  if (parts.length === 0) return undefined;

  let mod = false;
  let shift = false;
  let alt = false;
  let key = '';

  for (const part of parts) {
    const lower = part.toLowerCase();
    if (lower === 'ctrl' || lower === 'cmd' || lower === 'meta' || lower === 'mod' || lower === 'control') {
      mod = true;
    } else if (lower === 'shift') {
      shift = true;
    } else if (lower === 'alt' || lower === 'option') {
      alt = true;
    } else {
      key = lower.startsWith('f') && /^f\d{1,2}$/.test(lower) ? lower.toUpperCase() : part;
    }
  }

  if (!key) return undefined;
  return {
    key,
    ...(mod ? { mod: true } : {}),
    ...(shift ? { shift: true } : {}),
    ...(alt ? { alt: true } : {}),
  };
}
