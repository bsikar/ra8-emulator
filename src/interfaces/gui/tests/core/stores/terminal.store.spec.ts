import { TestBed } from '@angular/core/testing';
import { CAP_SHELL } from 'ra8-rpc-client';
import { describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { TerminalStore } from '../../../src/app/core/stores/terminal.store';

describe('TerminalStore', () => {
  it('opens PTY tabs, buffers shell_data, writes, resizes, and marks shell_exit', async () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const store = TestBed.inject(TerminalStore);

    const fakeClient = {
      shellOpen: vi.fn().mockResolvedValue(42),
      shellWrite: vi.fn().mockResolvedValue(true),
      shellResize: vi.fn().mockResolvedValue(true),
      shellClose: vi.fn().mockResolvedValue(true),
    };

    expect(store.hasShellCap()).toBe(false);
    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_SHELL);
    Object.defineProperty(rpc, 'activeClient', { configurable: true, get: () => fakeClient });
    expect(store.hasShellCap()).toBe(true);

    const id = await store.openTab(90, 28);
    expect(id).toBe(42);
    expect(store.activeTabId()).toBe(42);

    const chunks: string[] = [];
    const detach = store.registerSink(42, (chunk) => chunks.push(chunk));
    rpc.shellData$.next({ id: 42, bytes: new TextEncoder().encode('hello pty\r\n') });
    expect(store.getBufferedText(42)).toContain('hello pty');
    expect(chunks.join('')).toContain('hello pty');

    await store.write(42, 'ls\n');
    expect(fakeClient.shellWrite).toHaveBeenCalledTimes(1);
    await store.resize(42, 120, 40);
    expect(fakeClient.shellResize).toHaveBeenCalledWith({ id: 42, cols: 120, rows: 40 });

    rpc.shellExit$.next({ id: 42, exitCode: 0 });
    expect(store.activeTab()?.exited).toBe(true);
    expect(store.activeTab()?.exitCode).toBe(0);

    detach();
    await store.closeTab(42);
    expect(store.tabs().length).toBe(0);
    expect(fakeClient.shellClose).toHaveBeenCalledWith(42);

    fakeClient.shellOpen.mockRejectedValueOnce(new Error('PTY unavailable'));
    expect(await store.openTab(80, 24)).toBeNull();
    expect(store.lastError()).toContain('PTY unavailable');
  });
});
