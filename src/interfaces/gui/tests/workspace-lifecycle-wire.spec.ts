import { describe, expect, it } from 'vitest';
import {
  Method,
  decodeWorkspaceInfo,
  decodeWorkspaceRegistryPage,
  encodeSlice,
  encodeWorkspaceCreate,
  encodeWorkspaceId,
  encodeWorkspaceOpen,
} from 'ra8-rpc-client';

describe('workspace lifecycle RPC codecs', () => {
  it('defines workspace lifecycle opcodes 0x0146..0x014b and encodes requests', () => {
    expect(Method.WorkspaceCreate).toBe(0x0146);
    expect(Method.WorkspaceOpen).toBe(0x0147);
    expect(Method.WorkspaceInfo).toBe(0x0148);
    expect(Method.WorkspaceListWorkspaces).toBe(0x0149);
    expect(Method.WorkspaceDetach).toBe(0x014a);
    expect(Method.WorkspaceRemove).toBe(0x014b);

    const createBuf = encodeWorkspaceCreate({
      id: 'ws-alpha',
      name: 'Alpha Board',
      root: '~/work/alpha',
      preset: 'ra8d2',
      artifact: 'build/alpha.elf',
    });
    expect(createBuf.length).toBeGreaterThan(50);

    const openBuf = encodeWorkspaceOpen({ id: 'ws-alpha', root: '/tmp/alpha' });
    expect(openBuf.length).toBeGreaterThan(20);

    const idBuf = encodeWorkspaceId('ws-alpha');
    expect(idBuf.length).toBe(12);
  });

  it('decodes WorkspaceInfo and WorkspaceRegistryPage responses and rejects truncated frames', () => {
    const enc = new TextEncoder();
    const ts = new Uint8Array(16);
    const tsView = new DataView(ts.buffer);
    tsView.setBigInt64(0, 123456n, true);
    tsView.setBigInt64(8, 789012n, true);

    const parts = [
      new Uint8Array([1]),
      encodeSlice(enc.encode('ws-alpha')),
      encodeSlice(enc.encode('Alpha Board')),
      encodeSlice(enc.encode('/tmp/alpha')),
      encodeSlice(enc.encode('ra8d2')),
      encodeSlice(enc.encode('')),
      ts,
    ];
    const infoBuf = new Uint8Array(parts.reduce((acc, p) => acc + p.length, 0));
    let offset = 0;
    for (const part of parts) {
      infoBuf.set(part, offset);
      offset += part.length;
    }

    const info = decodeWorkspaceInfo(infoBuf);
    expect(info.attached).toBe(true);
    expect(info.id).toBe('ws-alpha');
    expect(info.name).toBe('Alpha Board');
    expect(info.root).toBe('/tmp/alpha');
    expect(info.preset).toBe('ra8d2');
    expect(info.createdNs).toBe(123456n);
    expect(info.updatedNs).toBe(789012n);

    expect(() => decodeWorkspaceInfo(new Uint8Array(0))).toThrow(/Truncated/);

    const activeSlice = encodeSlice(enc.encode('ws-alpha'));
    const jsonSlice = encodeSlice(
      enc.encode(
        '[{"id":"ws-alpha","name":"Alpha Board","root":"/tmp/alpha","preset":"ra8d2","artifact":"","created_ns":1,"updated_ns":2}]'
      )
    );
    const regBuf = new Uint8Array(2 + activeSlice.length + jsonSlice.length);
    new DataView(regBuf.buffer).setUint16(0, 1, true);
    regBuf.set(activeSlice, 2);
    regBuf.set(jsonSlice, 2 + activeSlice.length);

    const reg = decodeWorkspaceRegistryPage(regBuf);
    expect(reg.count).toBe(1);
    expect(reg.activeId).toBe('ws-alpha');
    expect(reg.entries[0]?.name).toBe('Alpha Board');
  });
});
