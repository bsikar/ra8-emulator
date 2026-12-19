import { Injectable, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import {
  Core,
  type Ra8BundleDocument,
  decodeRa8Bundle,
  encodeBundlePermalinkHash,
  encodeRa8Bundle,
  parseBundlePermalinkHash,
} from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { BoardStore } from '../stores/board.store';
import { DebugPointsStore } from '../stores/debug-points.store';
import { ExecutionStore } from '../stores/execution.store';
import { SdCardStore } from '../stores/sd-card.store';
import { WasmSessionService } from '../wasm/wasm-session.service';

export interface ExportedRa8Bundle {
  fileName: string;
  bytes: Uint8Array;
  document: Ra8BundleDocument;
}

/**
 * Exports/imports self-contained `.ra8bundle` snapshots and boots zero-backend
 * WASM sessions directly from `#ra8bundle=...` shareable permalink hashes.
 */
@Injectable({ providedIn: 'root' })
export class Ra8BundleService {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly wasm = inject(WasmSessionService);
  private readonly board = inject(BoardStore);
  private readonly execution = inject(ExecutionStore);
  private readonly points = inject(DebugPointsStore);
  private readonly sdCard = inject(SdCardStore);
  private readonly router = inject(Router);

  public readonly busy = signal<boolean>(false);
  public readonly lastLoadedName = signal<string | null>(null);
  public readonly lastPermalinkUrl = signal<string | null>(null);

  /** Build a `.ra8bundle` archive from the current session ELFs, board profile, SD image, and breakpoints. */
  public async exportCurrentBundle(options?: {
    name?: string;
    autoRun?: boolean;
  }): Promise<ExportedRa8Bundle> {
    const elf0Bytes = this.wasm.cpu0ElfBytes;
    const elf1Bytes = this.wasm.cpu1ElfBytes;
    const elf0Name = this.board.cpu0ElfName() ?? 'firmware.elf';
    const elf1Name = this.board.cpu1ElfName() ?? 'cpu1.elf';
    const baseName = (options?.name ?? elf0Name.replace(/\.(elf|axf|ra8app|bin)$/i, '')) || 'ra8-session';
    const sd = this.sdCard.stagedImage();
    const bps = Array.from(this.points.cpu0Breakpoints().keys()).map((addr) => addr >>> 0);

    const doc: Ra8BundleDocument = {
      version: 1,
      name: baseName,
      machine: this.board.boardProfileName() || 'ek-ra8d2',
      boardProfile: this.board.boardProfileRaw() || undefined,
      elf0: elf0Bytes ? { name: elf0Name, bytes: elf0Bytes } : undefined,
      elf1: elf1Bytes ? { name: elf1Name, bytes: elf1Bytes } : undefined,
      sdImage: sd ? { name: sd.name, bytes: sd.bytes } : undefined,
      breakpoints: bps.length > 0 ? bps : undefined,
      autoRun: Boolean(options?.autoRun),
      createdIso: new Date().toISOString(),
    };

    const bytes = await encodeRa8Bundle(doc);
    return { fileName: `${baseName}.ra8bundle`, bytes, document: doc };
  }

  /** Export and trigger a browser download of the current `.ra8bundle`. */
  public async downloadCurrentBundle(options?: { name?: string; autoRun?: boolean }): Promise<boolean> {
    try {
      const exported = await this.exportCurrentBundle(options);
      if (typeof document !== 'undefined' && typeof URL !== 'undefined') {
        const copy = new Uint8Array(exported.bytes.byteLength);
        copy.set(exported.bytes);
        const url = URL.createObjectURL(new Blob([copy], { type: 'application/octet-stream' }));
        const link = document.createElement('a');
        link.href = url;
        link.download = exported.fileName;
        link.click();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      }
      this.rpc.pushToast(`Exported ${exported.fileName} (${exported.bytes.byteLength} B)`);
      return true;
    } catch (err) {
      this.rpc.reportError('Export .ra8bundle failed', err);
      return false;
    }
  }

  /** Build a shareable `#ra8bundle=data:...` permalink URL for zero-backend browser playback. */
  public async createSharePermalink(options?: { name?: string; autoRun?: boolean }): Promise<string> {
    const exported = await this.exportCurrentBundle(options);
    const hash = encodeBundlePermalinkHash(exported.bytes);
    const origin = typeof window !== 'undefined' ? window.location.origin : 'http://127.0.0.1';
    const pathname = typeof window !== 'undefined' ? window.location.pathname : '/';
    const fullUrl = `${origin}${pathname}${hash}`;
    this.lastPermalinkUrl.set(fullUrl);
    return fullUrl;
  }

  /** Import a `.ra8bundle`, auto-boot zero-backend WASM mode, and restore images and breakpoints. */
  public async importBundleBytes(
    bytes: Uint8Array,
    fileName = 'session.ra8bundle',
    navigateOnLoad = true
  ): Promise<boolean> {
    if (this.busy()) return false;
    this.busy.set(true);
    try {
      const doc = await decodeRa8Bundle(bytes);
      if (doc.boardProfile) {
        this.board.importBoardProfileText(`${doc.machine}.board`, doc.boardProfile);
      }
      if (doc.sdImage) {
        this.sdCard.stageImage(doc.sdImage.name, doc.sdImage.bytes);
      }
      if (!this.wasm.active()) {
        const booted = await this.wasm.connectWasm({
          machine: doc.machine,
          boardProfile: doc.boardProfile,
        });
        if (!booted) return false;
      }
      if (doc.elf0) {
        const loaded = await this.board.loadElfFile(doc.elf0.name, doc.elf0.bytes, Core.Cpu0, {
          breakAtMain: false,
        });
        if (!loaded) return false;
      }
      if (doc.elf1) {
        await this.board.loadElfFile(doc.elf1.name, doc.elf1.bytes, Core.Cpu1, { breakAtMain: false });
      }
      await this.restoreBreakpoints(doc.breakpoints ?? []);
      this.lastLoadedName.set(doc.name || fileName);
      this.rpc.pushToast(`Loaded bundle ${doc.name} in Browser WASM mode`);
      if (doc.autoRun) {
        void this.execution.run();
      }
      if (navigateOnLoad) {
        try {
          await this.router.navigateByUrl('/debug');
        } catch (navErr) {
          this.rpc.noteOptionalError(navErr);
        }
      }
      return true;
    } catch (err) {
      this.rpc.reportError(`Import .ra8bundle failed (${fileName})`, err);
      return false;
    } finally {
      this.busy.set(false);
    }
  }

  /** Detect and boot a `#ra8bundle=...` permalink hash on app startup. */
  public async tryLoadFromLocationHash(hashOverride?: string): Promise<boolean> {
    const rawHash = hashOverride ?? (typeof window !== 'undefined' ? window.location.hash : '');
    const parsed = parseBundlePermalinkHash(rawHash);
    if (!parsed) return false;
    if (parsed.kind === 'inline') {
      return this.importBundleBytes(parsed.bundleBytes, 'permalink.ra8bundle');
    }
    try {
      const resp = await fetch(parsed.url);
      if (!resp.ok) {
        throw new Error(`HTTP ${resp.status} fetching ${parsed.url}`);
      }
      const bytes = new Uint8Array(await resp.arrayBuffer());
      return this.importBundleBytes(bytes, parsed.url.split('/').pop() || 'remote.ra8bundle');
    } catch (err) {
      this.rpc.reportError('Permalink bundle fetch failed', err);
      return false;
    }
  }

  private async restoreBreakpoints(addresses: readonly number[]): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client || addresses.length === 0) return;
    for (const addr of addresses) {
      try {
        await this.points.toggleBreakpoint(addr, Core.Cpu0);
      } catch (err) {
        this.rpc.noteOptionalError(err, 'Restore bundle breakpoint');
      }
    }
  }
}
