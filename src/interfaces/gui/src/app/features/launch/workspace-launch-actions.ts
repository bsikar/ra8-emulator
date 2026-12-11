import { Core } from 'ra8-rpc-client';
import type { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import type { BoardStore } from '../../core/stores/board.store';
import type { RecentElfStore } from '../../core/stores/recent-elf.store';
import type { WorkspaceStore } from '../../core/stores/workspace.store';
import { formatPresetArchSummary } from './launch-commands';
import type { NewWorkspacePayload } from './launch-new-workspace-dialog.component';

export interface WorkspaceCreationDeps {
  rpc: RpcConnectionStore;
  board: BoardStore;
  workspace: WorkspaceStore;
  recentElf: RecentElfStore;
}

export interface WorkspaceCreationOutcome {
  targetRoute: '/debug' | '/editor' | null;
}

/** Create or attach a directory-scoped workspace, persist metadata, and upload any optional ELF. */
export async function createWorkspaceSession(
  payload: NewWorkspacePayload,
  deps: WorkspaceCreationDeps
): Promise<WorkspaceCreationOutcome> {
  deps.board.selectBoardPreset(payload.preset.targetId);
  let recordId = `ws:${Date.now().toString(36)}`;
  let recordPath = payload.path;
  let attachedOnBackend = false;

  if (payload.cpu0ElfFile && !deps.rpc.isConnected() && payload.wsUrl.trim()) {
    await deps.rpc.connect(payload.wsUrl);
  }
  if (deps.rpc.isConnected()) {
    const created = await deps.workspace.createWorkspace({
      name: payload.name,
      root: payload.path,
      preset: payload.preset.targetId,
      artifact: payload.cpu0ElfFile?.name ?? '',
    });
    if (created?.attached) {
      recordId = created.id || recordId;
      recordPath = created.root || recordPath;
      attachedOnBackend = true;
    }
  }

  deps.workspace.recordRecentWorkspace({
    id: recordId,
    name: payload.name,
    path: recordPath,
    wsUrl: payload.wsUrl,
    pinned: false,
    targetModel: payload.preset.targetId.toUpperCase(),
    archSummary: formatPresetArchSummary(payload.preset),
    modeLabel: payload.modeLabel,
    artifactSummary: payload.cpu0ElfFile?.name ?? `${payload.preset.targetId.replace(/-/g, '_')}.board`,
  });

  if (payload.cpu0ElfFile && deps.rpc.isConnected()) {
    const { name, bytes } = payload.cpu0ElfFile;
    const ok = await deps.board.loadElfFile(name, bytes, Core.Cpu0, { breakAtMain: false });
    if (!ok) return { targetRoute: null };
    await deps.recentElf.recordLoadedElf({
      fileName: name,
      core: Core.Cpu0,
      wsUrl: payload.wsUrl,
      bytes,
    });
    return { targetRoute: '/debug' };
  }

  deps.rpc.pushToast(`Created workspace ${payload.name}`, 'neutral');
  if (attachedOnBackend || (deps.rpc.isConnected() && deps.workspace.hasWorkspaceCap())) {
    return { targetRoute: '/editor' };
  }
  return { targetRoute: null };
}
