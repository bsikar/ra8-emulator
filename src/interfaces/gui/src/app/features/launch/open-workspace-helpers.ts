import { type BoardPreset, type Core, type RA8RpcClient } from 'ra8-rpc-client';
import type { BoardStore } from '../../core/stores/board.store';
import type { RecentElfStore } from '../../core/stores/recent-elf.store';
import type { WorkspaceStore } from '../../core/stores/workspace.store';
import type { BrowserFileHandleLike } from '../../shared/utils/file-picker';
import { formatByteSize } from '../bundles/bundle-summary';
import {
  classifyWorkspaceFile,
  formatWorkspaceRpcError,
  isBinExtension,
  isBoardExtension,
  isElfExtension,
  validateWorkspaceRelativePath,
} from '../editor/workspace-file-routing';
import type { StagedBoardArtifact, StagedElfArtifact } from './launch-artifact';
import { formatPresetArchSummary } from './launch-commands';

export type RemoteOpenDecision =
  | { kind: 'stage-artifact'; cleanPath: string; fileName: string }
  | { kind: 'open-editor'; cleanPath: string }
  | { kind: 'error'; error: string };

/** Inspect a remote workspace path (confinement, extension, metadata, ELF magic) and pick viewer. */
export async function decideRemoteWorkspaceOpen(
  rawPath: string,
  client: RA8RpcClient | null
): Promise<RemoteOpenDecision> {
  const validated = validateWorkspaceRelativePath(rawPath);
  if (!validated.ok) return { kind: 'error', error: validated.error };
  const cleanPath = validated.path;
  const fileName = cleanPath.split('/').pop() ?? cleanPath;
  if (isElfExtension(cleanPath) || isBoardExtension(cleanPath) || isBinExtension(cleanPath)) {
    return { kind: 'stage-artifact', cleanPath, fileName };
  }
  if (!client) return { kind: 'open-editor', cleanPath };
  try {
    const meta = await client.workspaceMeta(cleanPath);
    const headBytes = meta.binary
      ? (await client.workspaceRead({ path: cleanPath, offset: 0n, length: 4 })).bytes
      : null;
    const viewKind = classifyWorkspaceFile(cleanPath, {
      meta,
      headBytes,
      treatBinAsFirmware: true,
    });
    if (viewKind === 'elf' || viewKind === 'board') {
      return { kind: 'stage-artifact', cleanPath, fileName };
    }
    return { kind: 'open-editor', cleanPath };
  } catch (err) {
    return { kind: 'error', error: formatWorkspaceRpcError(err, cleanPath) };
  }
}

export async function commitStagedBoard(
  brd: StagedBoardArtifact,
  preset: BoardPreset,
  targetUrl: string,
  board: BoardStore,
  workspace: WorkspaceStore
): Promise<boolean> {
  if (!board.importBoardProfileText(brd.name, brd.rawText)) return false;
  workspace.recordRecentWorkspace({
    id: `brd:${brd.name}`,
    name: brd.name.replace(/\.board$/i, ''),
    path: brd.sourcePath,
    wsUrl: targetUrl,
    pinned: false,
    targetModel: preset.targetId.toUpperCase(),
    archSummary: formatPresetArchSummary(preset),
    modeLabel: 'Board Profile',
    artifactSummary: brd.name,
  });
  return true;
}

export async function commitStagedElf(
  elf: StagedElfArtifact,
  preset: BoardPreset,
  opts: {
    targetUrl: string;
    core: Core;
    breakAtMain: boolean;
    handle: BrowserFileHandleLike | null;
    workspacePath: string | null;
    board: BoardStore;
    recentElf: RecentElfStore;
    workspace: WorkspaceStore;
  }
): Promise<boolean> {
  const ok = await opts.board.loadElfFile(elf.name, elf.bytes, opts.core, {
    breakAtMain: opts.breakAtMain,
  });
  if (!ok) return false;
  if (typeof document !== 'undefined') document.title = `${elf.name} — RA8 Emulator`;
  await opts.recentElf.recordLoadedElf({
    fileName: elf.name,
    core: opts.core,
    wsUrl: opts.targetUrl,
    handle: opts.handle,
    workspacePath: opts.workspacePath,
    bytes: elf.bytes,
  });
  opts.workspace.recordRecentWorkspace({
    id: `elf:${elf.name}`,
    name: elf.name.replace(/\.(elf|axf|ra8app)$/i, ''),
    path: elf.sourcePath,
    wsUrl: opts.targetUrl,
    pinned: false,
    targetModel: preset.targetId.toUpperCase(),
    archSummary: formatPresetArchSummary(preset),
    modeLabel: 'Prebuilt .elf',
    artifactSummary: formatByteSize(elf.bytes.length),
    entryAddress: elf.entryHex,
  });
  return true;
}
