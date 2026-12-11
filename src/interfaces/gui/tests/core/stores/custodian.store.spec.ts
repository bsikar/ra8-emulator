import { TestBed } from '@angular/core/testing';
import { CAP_CUSTODIAN, type CustodianEvent, type Hello } from 'ra8-rpc-client';
import { Subject } from 'rxjs';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { CustodianStore } from '../../../src/app/core/stores/custodian.store';

function createMockRpc(serverCaps = CAP_CUSTODIAN) {
  const connected$ = new Subject<Hello>();
  const disconnected$ = new Subject<void>();
  const custodianEvent$ = new Subject<CustodianEvent>();
  const capsSignal = vi.fn(() => serverCaps);
  const client = {
    subscribe: vi.fn(async () => true),
    custodianOverview: vi.fn(async () => ({
      boards: [{ board_id: 'ra8p1-bench-0', state: 'free', version: 3 }],
    })),
    custodianTake: vi.fn(async () => ({
      board_id: 'ra8p1-bench-0',
      lease_id: 'lease-1',
      generation: 1,
      expires_at: new Date(Date.now() + 1_200_000).toISOString(),
    })),
    custodianExtend: vi.fn(async () => ({
      board_id: 'ra8p1-bench-0',
      lease_id: 'lease-1',
      generation: 2,
      expires_at: new Date(Date.now() + 2_100_000).toISOString(),
    })),
    custodianRelease: vi.fn(async () => true),
    custodianCancelWait: vi.fn(async () => true),
  };

  return {
    connected$,
    disconnected$,
    custodianEvent$,
    client,
    rpcMock: {
      serverCaps: capsSignal,
      observeOnly: () => false,
      activeClient: client,
      connected$,
      disconnected$,
      custodianEvent$,
      pushToast: vi.fn(),
      noteOptionalError: vi.fn(),
    },
  };
}

describe('CustodianStore', () => {
  beforeEach(() => {
    TestBed.resetTestingModule();
  });

  it('tracks overview, take, extend, release, and reset on disconnect', async () => {
    const mock = createMockRpc();
    TestBed.configureTestingModule({
      providers: [CustodianStore, { provide: RpcConnectionStore, useValue: mock.rpcMock }],
    });
    const store = TestBed.inject(CustodianStore);
    expect(store.hasCustodianCap()).toBe(true);

    await store.refreshOverview();
    expect(store.boards()).toHaveLength(1);
    expect(store.boards()[0]?.board_id).toBe('ra8p1-bench-0');

    const took = await store.takeBoard('ra8p1-bench-0', 1200, 'debug', true);
    expect(took).toBe(true);
    expect(store.activeLease()?.lease_id).toBe('lease-1');
    expect(store.remainingSeconds()).toBeGreaterThan(1000);

    const extended = await store.extendLease('ra8p1-bench-0', 900);
    expect(extended).toBe(true);
    expect(store.activeLease()?.generation).toBe(2);

    const released = await store.releaseLease('ra8p1-bench-0');
    expect(released).toBe(true);
    expect(store.activeLease()).toBeNull();

    mock.disconnected$.next();
    expect(store.boards()).toHaveLength(0);
  });
});
