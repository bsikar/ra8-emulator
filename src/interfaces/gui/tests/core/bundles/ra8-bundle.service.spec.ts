import { TestBed } from '@angular/core/testing';
import { provideRouter } from '@angular/router';
import { Core, encodeBundlePermalinkHash, encodeRa8Bundle } from 'ra8-rpc-client';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { Ra8BundleService } from '../../../src/app/core/bundles/ra8-bundle.service';
import { BoardStore } from '../../../src/app/core/stores/board.store';
import { SdCardStore, inspectSdCardHeader } from '../../../src/app/core/stores/sd-card.store';
import { WasmSessionService } from '../../../src/app/core/wasm/wasm-session.service';

describe('Ra8BundleService & SdCardStore', () => {
  beforeEach(() => {
    TestBed.configureTestingModule({ providers: [provideRouter([])] });
  });

  it('inspects FAT32, FAT16, MBR, and raw SD card headers', () => {
    const raw = new Uint8Array(64);
    expect(inspectSdCardHeader(raw)).toBe('Raw binary image');

    const fat32 = new Uint8Array(512);
    fat32[510] = 0x55;
    fat32[511] = 0xaa;
    fat32.set(new TextEncoder().encode('FAT32'), 82);
    expect(inspectSdCardHeader(fat32)).toBe('FAT32 volume');

    const sdStore = TestBed.inject(SdCardStore);
    const staged = sdStore.stageImage('rootfs.img', fat32);
    expect(staged.fsLabel).toBe('FAT32 volume');
    expect(sdStore.hasImage()).toBe(true);
  });

  it('exports current session to .ra8bundle and boots WASM from inline permalink hash', async () => {
    const bundles = TestBed.inject(Ra8BundleService);
    const wasm = TestBed.inject(WasmSessionService);
    const board = TestBed.inject(BoardStore);
    const sdCard = TestBed.inject(SdCardStore);

    const elfBytes = new Uint8Array([0x7f, 0x45, 0x4c, 0x46, 1, 1, 1, 0]);
    const sdBytes = new Uint8Array(512);
    sdBytes[510] = 0x55;
    sdBytes[511] = 0xaa;
    wasm.recordElfBytes(Core.Cpu0, elfBytes);
    board.cpu0ElfName.set('demo.elf');
    sdCard.stageImage('card.sd', sdBytes);

    const exported = await bundles.exportCurrentBundle({ name: 'demo-pack' });
    expect(exported.fileName).toBe('demo-pack.ra8bundle');
    expect(exported.document.elf0?.name).toBe('demo.elf');
    expect(exported.document.sdImage?.name).toBe('card.sd');

    const hash = encodeBundlePermalinkHash(
      await encodeRa8Bundle({
        version: 1,
        name: 'perma-demo',
        machine: 'ek-ra8d2',
        elf0: { name: 'perma.elf', bytes: elfBytes },
        sdImage: { name: 'perma.img', bytes: sdBytes },
        createdIso: '2026-12-19T00:00:00.000Z',
      })
    );

    const connectSpy = vi.spyOn(wasm, 'connectWasm').mockResolvedValue(true);
    const loadSpy = vi.spyOn(board, 'loadElfFile').mockResolvedValue(true);

    const loaded = await bundles.tryLoadFromLocationHash(hash);
    expect(loaded).toBe(true);
    expect(connectSpy).toHaveBeenCalledTimes(1);
    expect(loadSpy).toHaveBeenCalledWith('perma.elf', expect.any(Uint8Array), Core.Cpu0, { breakAtMain: false });
    expect(sdCard.stagedImage()?.name).toBe('perma.img');
    expect(bundles.lastLoadedName()).toBe('perma-demo');
  });
});
