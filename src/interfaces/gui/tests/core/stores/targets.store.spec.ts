import { TestBed } from '@angular/core/testing';
import { CAP_TARGETS, type TargetEntry } from 'ra8-rpc-client';
import { describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { TargetsStore, targetKeyFor } from '../../../src/app/core/stores/targets.store';

function makeTargetEntry(): TargetEntry {
  return {
    target: {
      host_id: 'lab-1',
      probe_id: 'jlink-0',
      board_id: 'ek-ra8p1',
      probe_serial: '1234',
      board_serial: '5678',
      vendor: 'Renesas',
      model: 'EK-RA8P1',
      cores: 'cm85+cm33',
      transport: 'swd',
      connection: 'connected',
      disambiguation: 'usb-1',
      identity_verified: true,
      managed: true,
      operations: ['reset', 'halt'],
      capabilities: { build: false, flash: true, hardware_debug: true, emulation: false, npu: true },
    },
    generation: 3,
    reserved: false,
  };
}

describe('TargetsStore', () => {
  it('lists targets, selects keys, and streams progress during flashElfBytes', async () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const store = TestBed.inject(TargetsStore);
    const sample = makeTargetEntry();

    const fakeClient = {
      targetsList: vi.fn().mockResolvedValue({ json: '[]', targets: [sample] }),
      targetsReserve: vi.fn().mockResolvedValue(true),
      targetsRelease: vi.fn().mockResolvedValue(true),
      targetsPerform: vi.fn().mockResolvedValue('reset ok'),
      targetFlashElf: vi.fn(async (_sel, _bytes, _opts, onChunk) => {
        onChunk?.(50, 100);
        rpc.targetProgress$.next({ sequence: 1n, stage: 'verifying', json: '{"pct":85}' });
        return 'flashed';
      }),
    };

    rpc.connectionState.set('connected');
    rpc.serverCaps.set(CAP_TARGETS);
    Object.defineProperty(rpc, 'activeClient', { configurable: true, get: () => fakeClient });

    const listed = await store.refresh();
    expect(listed.length).toBe(1);
    const key = targetKeyFor(sample);
    store.selectTarget(key);
    expect(store.selectedTarget()?.target.board_id).toBe('ek-ra8p1');
    expect(store.activeTargetLabel()).toBe('Renesas EK-RA8P1');

    expect(await store.reserve(sample)).toBe(true);
    expect(await store.perform(sample, 'reset')).toBe('reset ok');

    const res = await store.flashElfBytes(sample, new Uint8Array([1, 2, 3, 4]), {
      reset: true,
      uart: false,
    });
    expect(res).toBe('flashed');
    expect(store.flashProgressPct()).toBe(100);
    expect(store.progressLog().some((l) => l.includes('verifying'))).toBe(true);
  });
});
