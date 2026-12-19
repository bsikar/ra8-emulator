import { parseExtensionKeybinding } from '../core/extensions/extension-keybindings';
import type { ContributedCommandEntry } from '../core/extensions/extension-storage';
import type { RecentElfEntry } from '../core/stores/recent-elf-db';
import type { CommandAction } from './command-mode.store';

export interface ShellCommandDeps {
  navigateByUrl: (url: string) => unknown;
  reloadActiveElf: () => unknown;
  openRecentElf: (entry: RecentElfEntry) => unknown;
  toggleFullScreen: () => unknown;
  toggleExplorer?: () => unknown;
  toggleSidebar?: () => unknown;
  toggleBottomDrawer?: () => unknown;
  openConsoleDrawer?: () => unknown;
  toggleRightAux?: () => unknown;
  newWorkspaceFile?: () => unknown;
  newWorkspaceFolder?: () => unknown;
  saveActiveEditorFile?: () => unknown;
  openSearchEverywhere: () => unknown;
  openFindInWorkspace?: () => unknown;
  openExtensions: () => unknown;
  toggleVim: () => unknown;
  toggleRunPause: () => unknown;
  stepOver: () => unknown;
  stepInto: () => unknown;
  stepOut?: () => unknown;
  resetTarget?: () => unknown;
  openSettings: () => unknown;
  openHelp: () => unknown;
  disconnectSession: () => unknown;
  executeExtensionCommand: (command: string) => unknown;
}

/** Build the complete topbar, shortcut, recent-ELF, and extension command list. */
export function buildShellCommandActions(
  deps: ShellCommandDeps,
  recentElfs: readonly RecentElfEntry[],
  extCmds: readonly ContributedCommandEntry[]
): CommandAction[] {
  const canExecute = (c: { connected: boolean; sessionLoaded: boolean; observeOnly: boolean }) =>
    c.connected && c.sessionLoaded && !c.observeOnly;

  const base: CommandAction[] = [
    // File menu
    { id: 'nav-new-ws', label: 'New Workspace...', category: 'session', menu: 'file', shortcut: { mod: true, shift: true, key: 'n' }, run: () => deps.navigateByUrl('/workspace/new') },
    { id: 'ws-new-file', label: 'New File...', category: 'file', menu: 'file', isEnabled: (c) => c.workspaceSupported, run: () => deps.newWorkspaceFile?.() },
    { id: 'ws-new-folder', label: 'New Folder...', category: 'file', menu: 'file', isEnabled: (c) => c.workspaceSupported, run: () => deps.newWorkspaceFolder?.() },
    { id: 'nav-open', label: 'Open ELF or Workspace...', category: 'session', menu: 'file', shortcut: { mod: true, key: 'o' }, run: () => deps.navigateByUrl('/open') },
    { id: 'editor-save', label: 'Save File', category: 'file', menu: 'file', shortcut: { mod: true, key: 's' }, isEnabled: (c) => c.hasDirtyEditorTab, run: () => deps.saveActiveEditorFile?.() },
    { id: 'reload-elf', label: 'Reload ELF', category: 'session', menu: 'file', shortcut: { mod: true, key: 'r' }, isEnabled: (c) => c.canReload, run: () => deps.reloadActiveElf() },
    { id: 'nav-import', label: 'Import Session Bundle (.tar)...', category: 'session', menu: 'file', shortcut: { mod: true, key: 'i' }, run: () => deps.navigateByUrl('/import') },
    { id: 'nav-connect', label: 'Connect Remote Host...', category: 'session', menu: 'file', shortcut: { mod: true, shift: true, key: 'r' }, run: () => deps.navigateByUrl('/connect') },
    { id: 'open-settings', label: 'Session Settings', category: 'session', menu: 'file', shortcut: { mod: true, key: ',' }, run: () => deps.openSettings() },
    { id: 'disconnect', label: 'Disconnect Session', category: 'session', menu: 'file', isEnabled: (c) => c.connected, run: () => deps.disconnectSession() },

    // Edit menu
    { id: 'find-in-workspace', label: 'Find in Workspace...', category: 'navigation', menu: 'edit', shortcut: { mod: true, shift: true, key: 'f' }, run: () => (deps.openFindInWorkspace ? deps.openFindInWorkspace() : deps.openSearchEverywhere()) },
    { id: 'open-search', label: 'Search Everywhere', category: 'navigation', menu: 'edit', shortcut: { mod: true, key: 'p' }, run: () => deps.openSearchEverywhere() },
    { id: 'toggle-vim', label: 'Toggle Vim Keybindings', category: 'session', menu: 'edit', run: () => deps.toggleVim() },

    // View menu
    { id: 'toggle-explorer', label: 'Toggle Primary Side Bar', category: 'navigation', menu: 'view', shortcut: { mod: true, key: 'b' }, run: () => (deps.toggleSidebar ? deps.toggleSidebar() : deps.toggleExplorer?.()) },
    { id: 'toggle-bottom-drawer', label: 'Toggle Bottom Drawer', category: 'navigation', menu: 'view', shortcut: { mod: true, key: 'j' }, run: () => deps.toggleBottomDrawer?.() },
    { id: 'toggle-right-aux', label: 'Toggle Right Aux Panel', category: 'navigation', menu: 'view', shortcut: { mod: true, alt: true, key: 'b' }, run: () => deps.toggleRightAux?.() },
    { id: 'nav-launch', label: 'Show Start Page', category: 'navigation', menu: 'view', run: () => deps.navigateByUrl('/launch') },
    { id: 'nav-editor', label: 'Go to Editor', category: 'navigation', menu: 'view', shortcut: { key: '1' }, run: () => deps.navigateByUrl('/editor') },
    { id: 'nav-debug', label: 'Go to Debug', category: 'navigation', menu: 'view', shortcut: { key: '2' }, run: () => deps.navigateByUrl('/debug') },
    { id: 'nav-hw', label: 'Go to Hardware', category: 'navigation', menu: 'view', shortcut: { key: '3' }, run: () => deps.navigateByUrl('/hardware') },
    { id: 'nav-rewind', label: 'Go to Rewind', category: 'navigation', menu: 'view', shortcut: { key: '4' }, run: () => deps.navigateByUrl('/rewind') },
    { id: 'nav-profile', label: 'Go to Profile', category: 'navigation', menu: 'view', shortcut: { key: '5' }, run: () => deps.navigateByUrl('/profile') },
    { id: 'open-extensions', label: 'Scripts & Extensions', category: 'extensions', menu: 'view', shortcut: { mod: true, shift: true, key: 'x' }, run: () => deps.openExtensions() },
    { id: 'nav-fullscreen', label: 'Full Screen', category: 'navigation', menu: 'view', shortcut: { mod: true, alt: true, key: 'f' }, run: () => deps.toggleFullScreen() },

    // Run menu
    { id: 'exec-run', label: 'Continue / Pause', category: 'execution', menu: 'run', shortcut: { key: 'F5' }, isEnabled: (c) => canExecute(c), run: () => deps.toggleRunPause() },
    { id: 'exec-over', label: 'Step Over', category: 'execution', menu: 'run', shortcut: { key: 'F10' }, isEnabled: (c) => canExecute(c) && !c.running, run: () => deps.stepOver() },
    { id: 'exec-into', label: 'Step Into', category: 'execution', menu: 'run', shortcut: { key: 'F11' }, isEnabled: (c) => canExecute(c) && !c.running, run: () => deps.stepInto() },
    { id: 'exec-out', label: 'Step Out', category: 'execution', menu: 'run', shortcut: { shift: true, key: 'F11' }, isEnabled: (c) => canExecute(c) && !c.running, run: () => deps.stepOut?.() },
    { id: 'exec-reset', label: 'Reset Target', category: 'execution', menu: 'run', isEnabled: (c) => canExecute(c), run: () => deps.resetTarget?.() },

    // Terminal & Help menus
    { id: 'nav-console', label: 'Open Console Drawer', category: 'navigation', menu: 'terminal', shortcut: { key: '6' }, run: () => (deps.openConsoleDrawer ? deps.openConsoleDrawer() : deps.navigateByUrl('/console')) },
    { id: 'open-help', label: 'Keyboard & Transport Help', category: 'help', menu: 'help', run: () => deps.openHelp() },
  ];

  const recentActions: CommandAction[] = recentElfs.map((entry, idx) => ({
    id: `recent-elf:${idx}`,
    label: `Open Recent: ${entry.fileName}`,
    category: 'file',
    run: () => deps.openRecentElf(entry),
  }));

  const dynamic: CommandAction[] = extCmds.map((c) => ({
    id: `ext:${c.extensionId}:${c.command}`,
    label: `${c.extensionName}: ${c.title}`,
    category: 'extensions',
    shortcut: parseExtensionKeybinding(c.keybinding),
    run: () => deps.executeExtensionCommand(c.command),
  }));

  return [...base, ...recentActions, ...dynamic];
}

export function activityForWorkbenchRoute(
  url: string
): 'explorer' | 'debug' | 'hardware' | 'rewind' | 'profile' | 'targets' | null {
  const path = (url || '').split('?')[0]?.split('#')[0] ?? '';
  if (path.startsWith('/editor')) return 'explorer';
  if (path.startsWith('/debug')) return 'debug';
  if (path.startsWith('/hardware')) return 'hardware';
  if (path.startsWith('/rewind')) return 'rewind';
  if (path.startsWith('/profile')) return 'profile';
  if (path.startsWith('/targets') || path.startsWith('/connect')) return 'targets';
  return null;
}
