import { EnvironmentInjector } from '@angular/core';
import { TestBed } from '@angular/core/testing';
import { provideRouter, Router } from '@angular/router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Core } from 'ra8-rpc-client';
import { appRoutes } from '../../src/app/app.routes';
import { RpcConnectionStore } from '../../src/app/core/rpc/rpc-connection.store';
import { BoardStore } from '../../src/app/core/stores/board.store';
import { RecentElfStore } from '../../src/app/core/stores/recent-elf.store';
import { WorkspaceStore } from '../../src/app/core/stores/workspace.store';
import { handleShellViewportDrop } from '../../src/app/shell/shell-drop-handler';
import { OfflineElfBufferStore } from '../../src/app/workbench/start/offline-elf-buffer.store';

function createDropEventWithFile(file: File): DragEvent {
  return {
    dataTransfer: {
      files: [file],
      items: [{ kind: 'file', getAsFile: () => file }],
    } as unknown as DataTransfer,
  } as DragEvent;
}

describe('handleShellViewportDrop', () => {
  afterEach(() => {
    vi.restoreAllMocks();
    localStorage.clear();
  });

  it('buffers dropped ELF offline, navigates to /launch, and avoids immediate error toast spam', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const injector = TestBed.inject(EnvironmentInjector);
    const router = TestBed.inject(Router);
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const recentElf = TestBed.inject(RecentElfStore);
    const workspace = TestBed.inject(WorkspaceStore);
    const buffer = TestBed.inject(OfflineElfBufferStore);

    vi.spyOn(rpc, 'connect').mockResolvedValue(false);
    vi.spyOn(router, 'url', 'get').mockReturnValue('/editor');
    const navSpy = vi.spyOn(router, 'navigateByUrl').mockResolvedValue(true);

    const file = new File([new Uint8Array([0x7f, 0x45, 0x4c, 0x46, 1, 1, 0, 0])], 'blink.elf');
    await handleShellViewportDrop(createDropEventWithFile(file), {
      injector,
      router,
      rpc,
      board,
      recentElf,
      workspace,
    });

    expect(buffer.visible()).toBe(true);
    expect(buffer.bufferedElf()?.fileName).toBe('blink.elf');
    expect(navSpy).toHaveBeenCalledWith('/launch');
    buffer.cancel();
  });

  it('loads dropped ELF immediately with breakAtMain: true when already connected', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const injector = TestBed.inject(EnvironmentInjector);
    const router = TestBed.inject(Router);
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const recentElf = TestBed.inject(RecentElfStore);
    const workspace = TestBed.inject(WorkspaceStore);

    rpc.connectionState.set('connected');
    const loadSpy = vi.spyOn(board, 'loadElfFile').mockResolvedValue(true);
    vi.spyOn(recentElf, 'recordLoadedElf').mockResolvedValue(null);
    const navSpy = vi.spyOn(router, 'navigateByUrl').mockResolvedValue(true);

    const file = new File([new Uint8Array([0x7f, 0x45, 0x4c, 0x46, 1, 1, 0, 0])], 'demo.elf');
    await handleShellViewportDrop(createDropEventWithFile(file), {
      injector,
      router,
      rpc,
      board,
      recentElf,
      workspace,
    });

    expect(loadSpy).toHaveBeenCalledWith('demo.elf', expect.any(Uint8Array), Core.Cpu0, { breakAtMain: true });
    expect(navSpy).toHaveBeenCalledWith('/debug');
  });
});
