import { describe, expect, it } from 'vitest';
import {
  WORKSPACE_META_BYTES,
  WORKSPACE_SEARCH_FLAG_CASE_INSENSITIVE,
  WORKSPACE_SEARCH_FLAG_REGEX,
  WORKSPACE_TREE_FLAG_SKIP_IGNORED,
  WorkspaceCreateKind,
  WorkspaceEntryKind,
  decodeWorkspaceMeta,
  decodeWorkspaceSearchResult,
  decodeWorkspaceTextContents,
  decodeWorkspaceTreePage,
  encodeSlice,
  encodeWorkspaceCreateEntry,
  encodeWorkspaceDeleteEntry,
  encodeWorkspaceMoveEntry,
  encodeWorkspaceReadText,
  encodeWorkspaceSearch,
  encodeWorkspaceTree,
  encodeWorkspaceVersion,
} from 'ra8-rpc-client';

describe('workspace file and search RPC codecs', () => {
  it('encodes tree, create, move, delete, read_text, and search requests', () => {
    const treeBuf = encodeWorkspaceTree({
      path: 'src',
      maxDepth: 6,
      maxEntries: 128,
      skipIgnored: true,
    });
    const treeView = new DataView(treeBuf.buffer);
    expect(treeView.getUint16(7, true)).toBe(6);
    expect(treeView.getUint16(9, true)).toBe(128);
    expect(treeBuf[11]).toBe(WORKSPACE_TREE_FLAG_SKIP_IGNORED);

    const createBuf = encodeWorkspaceCreateEntry({
      path: 'src/app.zig',
      kind: WorkspaceCreateKind.File,
      mkdirP: true,
    });
    expect(createBuf[createBuf.length - 2]).toBe(WorkspaceCreateKind.File);
    expect(createBuf[createBuf.length - 1]).toBe(1);

    const moveBuf = encodeWorkspaceMoveEntry({ from: 'a', to: 'b', overwrite: true });
    expect(moveBuf[moveBuf.length - 1]).toBe(1);

    const delBuf = encodeWorkspaceDeleteEntry({ path: 'tmp', recursive: true });
    expect(delBuf[delBuf.length - 1]).toBe(1);

    const readBuf = encodeWorkspaceReadText({
      path: 'a.c',
      offset: 16n,
      length: 512,
      rejectBinary: true,
    });
    expect(readBuf[readBuf.length - 1]).toBe(1);

    const searchBuf = encodeWorkspaceSearch({
      path: 'src',
      query: 'reg_\\d+',
      regex: true,
      caseInsensitive: true,
      maxResults: 50,
      maxFiles: 20,
    });
    const tail = searchBuf.length - 5;
    expect(searchBuf[tail]).toBe(
      WORKSPACE_SEARCH_FLAG_REGEX | WORKSPACE_SEARCH_FLAG_CASE_INSENSITIVE
    );
    const sView = new DataView(searchBuf.buffer);
    expect(sView.getUint16(tail + 1, true)).toBe(50);
    expect(sView.getUint16(tail + 3, true)).toBe(20);
  });

  it('decodes meta, text contents, tree page, and search result replies', () => {
    const metaBuf = new Uint8Array(WORKSPACE_META_BYTES);
    const metaView = new DataView(metaBuf.buffer);
    metaView.setUint8(0, WorkspaceEntryKind.File);
    metaView.setUint8(1, 1);
    metaView.setBigUint64(2, 4096n, true);
    metaView.setBigInt64(10, 1700000000n, true);
    metaView.setBigUint64(18, 99n, true);
    const meta = decodeWorkspaceMeta(metaBuf);
    expect(meta.kind).toBe(WorkspaceEntryKind.File);
    expect(meta.binary).toBe(true);
    expect(meta.size).toBe(4096n);
    expect(meta.identity).toBe(99n);

    const verSlice = encodeSlice(
      encodeWorkspaceVersion({
        kind: WorkspaceEntryKind.File,
        size: 4n,
        modifiedNs: 1n,
        identity: 2n,
      })
    );
    const bodySlice = encodeSlice(new TextEncoder().encode('code'));
    const txtBuf = new Uint8Array(verSlice.length + 2 + bodySlice.length);
    txtBuf.set(verSlice, 0);
    txtBuf[verSlice.length] = 1;
    txtBuf[verSlice.length + 1] = 0;
    txtBuf.set(bodySlice, verSlice.length + 2);
    const txt = decodeWorkspaceTextContents(txtBuf);
    expect(txt.eof).toBe(true);
    expect(txt.binary).toBe(false);
    expect(new TextDecoder().decode(txt.bytes)).toBe('code');

    const treeJson = new TextEncoder().encode(
      '[{"path":"src/main.zig","name":"main.zig","kind":"file","size":10,"modified_ns":5}]'
    );
    const treeSlice = encodeSlice(treeJson);
    const pageBuf = new Uint8Array(5 + treeSlice.length);
    new DataView(pageBuf.buffer).setUint32(0, 1, true);
    pageBuf[4] = 0;
    pageBuf.set(treeSlice, 5);
    const page = decodeWorkspaceTreePage(pageBuf);
    expect(page.count).toBe(1);
    expect(page.truncated).toBe(false);
    expect(page.entries[0]?.path).toBe('src/main.zig');

    const searchJson = new TextEncoder().encode(
      '[{"path":"src/main.zig","matches":[{"line":2,"column":5,"length":6,"preview":"const reg_01 = 1;"}]}]'
    );
    const searchSlice = encodeSlice(searchJson);
    const srBuf = new Uint8Array(17 + searchSlice.length);
    const srView = new DataView(srBuf.buffer);
    srView.setUint32(0, 1, true);
    srView.setUint32(4, 1, true);
    srView.setUint32(8, 3, true);
    srView.setUint32(12, 1, true);
    srBuf[16] = 0;
    srBuf.set(searchSlice, 17);
    const sr = decodeWorkspaceSearchResult(srBuf);
    expect(sr.fileCount).toBe(1);
    expect(sr.matchCount).toBe(1);
    expect(sr.searchedFiles).toBe(3);
    expect(sr.skippedBinary).toBe(1);
    expect(sr.results[0]?.matches[0]?.line).toBe(2);
  });
});
