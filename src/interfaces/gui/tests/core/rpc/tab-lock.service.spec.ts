import { TestBed } from '@angular/core/testing';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { type Hello, RA8RpcClient } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import {
  TAB_LOCK_CONFLICT_MESSAGE,
  TabLockService,
  type WebLockHandle,
  type WebLockManagerLike,
  type WebLockRequestOptions,
} from '../../../src/app/core/rpc/tab-lock.service';

interface FakeLockSlot {
  held: boolean;
  releaseCurrent: (() => void) | null;
}

function createSharedMockLockManager(): { manager: WebLockManagerLike; slots: Map<string, FakeLockSlot> } {
  const slots = new Map<string, FakeLockSlot>();
  const manager: WebLockManagerLike = {
    request: async <T>(
      name: string,
      options: WebLockRequestOptions,
      callback: (lock: WebLockHandle | null) => Promise<T> | T
    ): Promise<T> => {
      const slot = slots.get(name) ?? { held: false, releaseCurrent: null };
      slots.set(name, slot);
      if (options.ifAvailable && slot.held) {
        return callback(null);
      }
      if (options.steal && slot.held) {
        slot.releaseCurrent?.();
        slot.held = false;
      }
      slot.held = true;
      let resolved = false;
      const donePromise = new Promise<void>((res) => {
        slot.releaseCurrent = () => {
          if (!resolved) {
            resolved = true;
            slot.held = false;
            res();
          }
        };
      });
      try {
        const result = await Promise.race([
          Promise.resolve(callback({ name, mode: options.mode ?? 'exclusive' })),
          donePromise.then(() => undefined as unknown as T),
        ]);
        return result;
      } finally {
        slot.releaseCurrent?.();
      }
    },
  };
  return { manager, slots };
}

describe('TabLockService & multi-tab guard', () => {
  const originalLocksDescriptor = Object.getOwnPropertyDescriptor(navigator, 'locks');

  afterEach(() => {
    vi.restoreAllMocks();
    if (originalLocksDescriptor) {
      Object.defineProperty(navigator, 'locks', originalLocksDescriptor);
    } else {
      Reflect.deleteProperty(navigator as unknown as Record<string, unknown>, 'locks');
    }
  });

  it('no-ops cleanly when navigator.locks is unavailable', async () => {
    Reflect.deleteProperty(navigator as unknown as Record<string, unknown>, 'locks');
    const svc = TestBed.inject(TabLockService);
    const res = await svc.acquire('ws://127.0.0.1:4567');
    expect(res.acquired).toBe(true);
    expect(res.lockName).toBe('ra8-ws:ws://127.0.0.1:4567');
    svc.release();
  });

  it('holds lock for connection lifetime, blocks second tab without opening socket, and releases on disconnect', async () => {
    const { manager, slots } = createSharedMockLockManager();
    Object.defineProperty(navigator, 'locks', { value: manager, configurable: true });

    const tabA = new TabLockService();
    const resA = await tabA.acquire('ws://127.0.0.1:4567');
    expect(resA.acquired).toBe(true);
    expect(slots.get('ra8-ws:ws://127.0.0.1:4567')?.held).toBe(true);

    TestBed.configureTestingModule({});
    const rpcB = TestBed.inject(RpcConnectionStore);
    const connectSpy = vi.spyOn(RA8RpcClient.prototype, 'connect');
    const t0 = performance.now();
    const ok = await rpcB.connect('ws://127.0.0.1:4567');
    const elapsedMs = performance.now() - t0;

    expect(ok).toBe(false);
    expect(elapsedMs).toBeLessThan(500);
    expect(connectSpy).not.toHaveBeenCalled();
    expect(rpcB.errorMessage()).toBe(TAB_LOCK_CONFLICT_MESSAGE);
    expect(rpcB.lockConflictUrl()).toBe('ws://127.0.0.1:4567');
    expect(rpcB.toasts().some((t) => t.message === TAB_LOCK_CONFLICT_MESSAGE)).toBe(true);

    tabA.release();
    await Promise.resolve();
    expect(slots.get('ra8-ws:ws://127.0.0.1:4567')?.held).toBe(false);
    tabA.ngOnDestroy();
  });

  it('steals the lock via Take Control and disconnects previous tab cleanly without reconnect storm', async () => {
    const { manager } = createSharedMockLockManager();
    Object.defineProperty(navigator, 'locks', { value: manager, configurable: true });

    const tabA = new TabLockService();
    const lostEvents: string[] = [];
    const resA = await tabA.acquire('ws://127.0.0.1:4567', {
      onLost: (name) => lostEvents.push(name),
    });
    expect(resA.acquired).toBe(true);

    TestBed.configureTestingModule({});
    const rpcB = TestBed.inject(RpcConnectionStore);
    const fakeHello: Hello = { magic: 0, version: 1, caps: 0 };
    const connectSpy = vi.spyOn(RA8RpcClient.prototype, 'connect').mockResolvedValue(fakeHello);
    vi.spyOn(RA8RpcClient.prototype, 'subscribe').mockResolvedValue(undefined);
    vi.spyOn(RA8RpcClient.prototype, 'disconnect').mockImplementation(() => {});

    const stoleOk = await rpcB.takeControl('ws://127.0.0.1:4567');
    await new Promise((r) => setTimeout(r, 20));

    expect(stoleOk).toBe(true);
    expect(connectSpy).toHaveBeenCalledTimes(1);
    expect(lostEvents).toEqual(['ra8-ws:ws://127.0.0.1:4567']);
    expect(rpcB.lockConflictUrl()).toBeNull();

    rpcB.disconnect(true);
    tabA.ngOnDestroy();
  });

  it('releases the lock when RpcConnectionStore disconnects', async () => {
    const { manager, slots } = createSharedMockLockManager();
    Object.defineProperty(navigator, 'locks', { value: manager, configurable: true });

    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const fakeHello: Hello = { magic: 0, version: 1, caps: 0 };
    vi.spyOn(RA8RpcClient.prototype, 'connect').mockResolvedValue(fakeHello);
    vi.spyOn(RA8RpcClient.prototype, 'subscribe').mockResolvedValue(undefined);
    vi.spyOn(RA8RpcClient.prototype, 'disconnect').mockImplementation(() => {});

    const ok = await rpc.connect('ws://127.0.0.1:4568');
    expect(ok).toBe(true);
    expect(slots.get('ra8-ws:ws://127.0.0.1:4568')?.held).toBe(true);

    rpc.disconnect(true);
    await Promise.resolve();
    expect(slots.get('ra8-ws:ws://127.0.0.1:4568')?.held).toBe(false);
  });
});
