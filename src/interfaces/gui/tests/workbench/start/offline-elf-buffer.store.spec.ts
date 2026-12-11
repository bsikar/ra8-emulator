import { TestBed } from '@angular/core/testing';
import { provideRouter, Router } from '@angular/router';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Core } from 'ra8-rpc-client';
import { appRoutes } from '../../../src/app/app.routes';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { BoardStore } from '../../../src/app/core/stores/board.store';
import { RecentElfStore } from '../../../src/app/core/stores/recent-elf.store';
import { WorkspaceStore } from '../../../src/app/core/stores/workspace.store';
import {
  OFFLINE_SERVE_COMMAND,
  OfflineElfBufferStore,
  resolveQuickDropBreakAtMain,
} from '../../../src/app/workbench/start/offline-elf-buffer.store';

function makeMinimalArmElfBytes(): Uint8Array {
  const bytes = new Uint8Array(64);
  bytes[0] = 0x7f;
  bytes[1] = 0x45;
  bytes[2] = 0x4c;
  bytes[3] = 0x46;
  bytes[4] = 1;
  bytes[5] = 1;
  bytes[18] = 40;
  return bytes;
}

describe('OfflineElfBufferStore', () => {
  afterEach(() => {
    vi.useRealTimers();
    vi.restoreAllMocks();
    localStorage.clear();
  });

  it('buffers dropped ELF when offline, probes ws://127.0.0.1:4567, auto-retries every 2s, and loads with breakAtMain: true on connect', async () => {
    vi.useFakeTimers();
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const recentElf = TestBed.inject(RecentElfStore);
    const workspace = TestBed.inject(WorkspaceStore);
    const router = TestBed.inject(Router);
    const buffer = TestBed.inject(OfflineElfBufferStore);

    let probeAttempts = 0;
    const connectSpy = vi.spyOn(rpc, 'connect').mockImplementation(async (url = rpc.serverUrl()) => {
      probeAttempts += 1;
      if (probeAttempts < 3) return false;
      rpc.serverUrl.set(url);
      rpc.connectionState.set('connected');
      return true;
    });
    const loadSpy = vi.spyOn(board, 'loadElfFile').mockResolvedValue(true);
    const recSpy = vi.spyOn(recentElf, 'recordLoadedElf').mockResolvedValue(null);
    const navSpy = vi.spyOn(router, 'navigateByUrl').mockResolvedValue(true);

    const bytes = makeMinimalArmElfBytes();
    const immediate = await buffer.loadOrBufferElf({ fileName: 'blink.elf', bytes });

    expect(immediate).toBe(false);
    expect(connectSpy).toHaveBeenCalledWith('ws://127.0.0.1:4567', true);
    expect(buffer.visible()).toBe(true);
    expect(buffer.retrying()).toBe(true);
    expect(buffer.status()).toBe('waiting');
    expect(buffer.command).toBe(OFFLINE_SERVE_COMMAND);

    await vi.advanceTimersByTimeAsync(2000);
    expect(probeAttempts).toBe(2);
    expect(buffer.status()).toBe('waiting');

    await vi.advanceTimersByTimeAsync(2000);
    expect(probeAttempts).toBe(3);
    expect(loadSpy).toHaveBeenCalledWith('blink.elf', expect.any(Uint8Array), Core.Cpu0, { breakAtMain: true });
    expect(recSpy).toHaveBeenCalledTimes(1);
    expect(workspace.recentWorkspaces().some((w) => w.id === 'elf:blink.elf')).toBe(true);
    expect(navSpy).toHaveBeenCalledWith('/debug');
    expect(buffer.visible()).toBe(false);
    expect(buffer.bufferedElf()).toBeNull();
  });

  it('allows cancelling an offline ELF auto-retry cleanly', async () => {
    vi.useFakeTimers();
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const buffer = TestBed.inject(OfflineElfBufferStore);

    const connectSpy = vi.spyOn(rpc, 'connect').mockResolvedValue(false);
    await buffer.loadOrBufferElf({ fileName: 'app.elf', bytes: makeMinimalArmElfBytes() });

    expect(buffer.visible()).toBe(true);
    expect(connectSpy).toHaveBeenCalledTimes(1);

    buffer.cancel();
    expect(buffer.visible()).toBe(false);
    expect(buffer.status()).toBe('cancelled');

    await vi.advanceTimersByTimeAsync(10_000);
    expect(connectSpy).toHaveBeenCalledTimes(1);
  });

  it('stops auto-retrying after 2 minutes with timeout status', async () => {
    vi.useFakeTimers();
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const buffer = TestBed.inject(OfflineElfBufferStore);

    vi.spyOn(rpc, 'connect').mockResolvedValue(false);
    await buffer.loadOrBufferElf({ fileName: 'timeout.elf', bytes: makeMinimalArmElfBytes() });

    await vi.advanceTimersByTimeAsync(122_000);
    expect(buffer.status()).toBe('timeout');
    expect(buffer.retrying()).toBe(false);
    expect(buffer.errorDetail()).toContain('2 minutes');
  });

  it('falls back gracefully when main is missing after ELF upload', async () => {
    TestBed.configureTestingModule({ providers: [provideRouter(appRoutes)] });
    const rpc = TestBed.inject(RpcConnectionStore);
    const board = TestBed.inject(BoardStore);
    const router = TestBed.inject(Router);
    const buffer = TestBed.inject(OfflineElfBufferStore);

    rpc.connectionState.set('connected');
    board.cpu0ElfName.set('nomain.elf');
    const loadSpy = vi
      .spyOn(board, 'loadElfFile')
      .mockResolvedValueOnce(false)
      .mockResolvedValueOnce(true);
    vi.spyOn(router, 'navigateByUrl').mockResolvedValue(true);

    const ok = await buffer.loadOrBufferElf({ fileName: 'nomain.elf', bytes: makeMinimalArmElfBytes() });
    expect(ok).toBe(true);
    expect(loadSpy).toHaveBeenNthCalledWith(1, 'nomain.elf', expect.any(Uint8Array), Core.Cpu0, { breakAtMain: true });
    expect(loadSpy).toHaveBeenNthCalledWith(2, 'nomain.elf', expect.any(Uint8Array), Core.Cpu0, { breakAtMain: false });
    expect(resolveQuickDropBreakAtMain(makeMinimalArmElfBytes())).toBe(true);
  });
});
