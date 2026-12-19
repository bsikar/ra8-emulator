import type { EnvironmentInjector } from '@angular/core';
import type { Router } from '@angular/router';
import type { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import type { BoardStore } from '../core/stores/board.store';
import type { RecentElfStore } from '../core/stores/recent-elf.store';
import type { WorkspaceStore } from '../core/stores/workspace.store';
import { extractDroppedFileWithHandle, readBlobBytes } from '../shared/utils/file-picker';

export interface ShellDropDeps {
  injector: EnvironmentInjector;
  router: Router;
  rpc: RpcConnectionStore;
  board: BoardStore;
  recentElf: RecentElfStore;
  workspace: WorkspaceStore;
}

/** Handles `.board`, `.tar`/`.tgz`, and firmware `.elf` files dropped onto the shell viewport. */
export async function handleShellViewportDrop(
  event: DragEvent,
  deps: ShellDropDeps
): Promise<void> {
  const picked = await extractDroppedFileWithHandle(event.dataTransfer);
  if (!picked) return;
  const { file, handle } = picked;
  const lower = file.name.toLowerCase();
  if (lower.endsWith('.board')) {
    const rawText = new TextDecoder().decode(await readBlobBytes(file));
    deps.board.importBoardProfileText(file.name, rawText);
    return;
  }
  if (lower.endsWith('.ra8bundle')) {
    const { Ra8BundleService } = await import('../core/bundles/ra8-bundle.service');
    await deps.injector.get(Ra8BundleService).importBundleBytes(await readBlobBytes(file), file.name);
    return;
  }
  if (/\.(img|sd|fat|vhd)$/i.test(lower)) {
    const { SdCardStore } = await import('../core/stores/sd-card.store');
    const staged = deps.injector.get(SdCardStore).stageImage(file.name, await readBlobBytes(file));
    deps.rpc.pushToast(`Staged SD image ${staged.name} (${staged.fsLabel}, ${staged.sizeBytes} B)`);
    return;
  }
  if (lower.endsWith('.tar') || lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) {
    const { RewindStore } = await import('../core/stores/rewind.store');
    const rewind = deps.injector.get(RewindStore);
    const preview = await rewind.previewStagedArchive(await readBlobBytes(file), file.name);
    if (preview) {
      deps.rpc.pushToast(`Staged archive ${file.name} (${preview.entries.length} entries)`);
    }
    await deps.router.navigateByUrl('/import');
    return;
  }
  const bytes = await readBlobBytes(file);
  const hasElfExt = /\.(elf|axf|ra8app|bin)$/i.test(lower);
  const hasElfMagic =
    bytes.length >= 4 && bytes[0] === 0x7f && bytes[1] === 0x45 && bytes[2] === 0x4c && bytes[3] === 0x46;
  if (!hasElfExt && !hasElfMagic) {
    deps.rpc.pushToast(
      `Unsupported file "${file.name}". Drop .elf, .ra8app, .ra8bundle, .sd/.img, .board, or .tar/.tgz.`,
      'fault',
      5000
    );
    return;
  }

  const { OfflineElfBufferStore } = await import('../workbench/start/offline-elf-buffer.store');
  const offlineBuffer = deps.injector.get(OfflineElfBufferStore);
  const loaded = await offlineBuffer.loadOrBufferElf({
    fileName: file.name,
    bytes,
    handle,
  });
  if (!loaded && offlineBuffer.visible()) {
    const currentUrl = deps.router.url;
    if (currentUrl !== '/' && !currentUrl.startsWith('/launch')) {
      await deps.router.navigateByUrl('/launch');
    }
  }
}
