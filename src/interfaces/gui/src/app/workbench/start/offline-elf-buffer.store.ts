import { Injectable, OnDestroy, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { Subscription } from 'rxjs';
import { Core, DEFAULT_RPC_URL, parseElfSymbols } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BoardStore } from '../../core/stores/board.store';
import { RecentElfStore } from '../../core/stores/recent-elf.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';
import type { BrowserFileHandleLike } from '../../shared/utils/file-picker';

export const OFFLINE_PROBE_URL = DEFAULT_RPC_URL;
export const OFFLINE_SERVE_COMMAND = 'ra8_emulator serve --listen tcp:127.0.0.1:4567';
export const OFFLINE_RETRY_INTERVAL_MS = 2_000;
export const OFFLINE_MAX_WAIT_MS = 120_000;

export type OfflineElfStatus = 'idle' | 'probing' | 'waiting' | 'loading' | 'timeout' | 'cancelled';

export interface BufferedElfEntry {
  fileName: string;
  bytes: Uint8Array;
  handle: BrowserFileHandleLike | null;
  targetUrl: string;
}

export interface LoadOrBufferElfParams {
  fileName: string;
  bytes: Uint8Array;
  handle?: BrowserFileHandleLike | null;
  targetUrl?: string;
  navigateOnLoad?: boolean;
}

/** Decide whether quick-drop should halt at `main`, falling back to reset when `.symtab` lacks `main`. */
export function resolveQuickDropBreakAtMain(bytes: Uint8Array): boolean {
  try {
    const syms = parseElfSymbols(bytes);
    if (syms.length > 0 && !syms.some((s) => s.name === 'main')) {
      return false;
    }
  } catch (err) {
    void err;
  }
  return true;
}

/** Buffers dropped/picked firmware ELFs while offline and auto-loads as soon as local RPC comes up. */
@Injectable({ providedIn: 'root' })
export class OfflineElfBufferStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly board = inject(BoardStore);
  private readonly recentElf = inject(RecentElfStore);
  private readonly workspace = inject(WorkspaceStore);
  private readonly router = inject(Router);
  private readonly subs = new Subscription();

  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private deadlineMs = 0;
  private probeInFlight = false;
  private retryIntervalMs = OFFLINE_RETRY_INTERVAL_MS;
  private maxWaitMs = OFFLINE_MAX_WAIT_MS;
  private navigateOnLoad = true;

  public readonly bufferedElf = signal<BufferedElfEntry | null>(null);
  public readonly status = signal<OfflineElfStatus>('idle');
  public readonly attemptCount = signal<number>(0);
  public readonly remainingSeconds = signal<number>(120);
  public readonly errorDetail = signal<string | null>(null);
  public readonly command = OFFLINE_SERVE_COMMAND;

  public readonly visible = computed<boolean>(
    () => this.bufferedElf() !== null && this.status() !== 'idle' && this.status() !== 'cancelled'
  );
  public readonly retrying = computed<boolean>(
    () => this.status() === 'probing' || this.status() === 'waiting'
  );

  constructor() {
    this.subs.add(
      this.rpc.connected$.subscribe(() => {
        if (this.status() === 'waiting' && !this.probeInFlight && this.bufferedElf()) {
          this.clearRetryTimer();
          void this.consumeBufferedAfterConnect();
        }
      })
    );
  }

  public configureTimingForTest(retryIntervalMs: number, maxWaitMs: number): void {
    this.retryIntervalMs = Math.max(10, retryIntervalMs);
    this.maxWaitMs = Math.max(this.retryIntervalMs, maxWaitMs);
  }

  public async loadOrBufferElf(params: LoadOrBufferElfParams): Promise<boolean> {
    this.navigateOnLoad = params.navigateOnLoad ?? true;
    if (this.rpc.isConnected()) {
      return this.loadIntoConnectedSession(params.fileName, params.bytes, params.handle ?? null, this.navigateOnLoad);
    }
    this.clearRetryTimer();
    const targetUrl = (params.targetUrl ?? OFFLINE_PROBE_URL).trim() || OFFLINE_PROBE_URL;
    this.bufferedElf.set({
      fileName: params.fileName,
      bytes: new Uint8Array(params.bytes),
      handle: params.handle ?? null,
      targetUrl,
    });
    this.deadlineMs = Date.now() + this.maxWaitMs;
    this.attemptCount.set(0);
    this.remainingSeconds.set(Math.ceil(this.maxWaitMs / 1000));
    this.errorDetail.set(null);

    const loaded = await this.probeOnce();
    if (!loaded && this.status() === 'waiting') {
      this.rpc.pushToast(`Buffered ${params.fileName} — waiting for ${targetUrl}`, 'neutral', 5000);
      this.scheduleNextRetry();
    }
    return loaded;
  }

  public async retryNow(): Promise<boolean> {
    const entry = this.bufferedElf();
    if (!entry || this.probeInFlight) return false;
    this.clearRetryTimer();
    this.deadlineMs = Date.now() + this.maxWaitMs;
    this.remainingSeconds.set(Math.ceil(this.maxWaitMs / 1000));
    this.errorDetail.set(null);
    const loaded = await this.probeOnce();
    if (!loaded && this.status() === 'waiting') {
      this.scheduleNextRetry();
    }
    return loaded;
  }

  public cancel(): void {
    this.clearRetryTimer();
    this.bufferedElf.set(null);
    this.status.set('cancelled');
    this.errorDetail.set(null);
  }

  public ngOnDestroy(): void {
    this.clearRetryTimer();
    this.subs.unsubscribe();
  }

  private async onRetryTick(): Promise<void> {
    const entry = this.bufferedElf();
    if (!entry || this.status() !== 'waiting') return;
    const loaded = await this.probeOnce();
    if (!loaded && this.status() === 'waiting') {
      this.scheduleNextRetry();
    }
  }

  private async probeOnce(): Promise<boolean> {
    const entry = this.bufferedElf();
    if (!entry || this.probeInFlight) return false;
    this.probeInFlight = true;
    this.status.set('probing');
    this.attemptCount.update((n) => n + 1);
    this.remainingSeconds.set(Math.max(0, Math.ceil((this.deadlineMs - Date.now()) / 1000)));
    try {
      const connected = await this.rpc.connect(entry.targetUrl, true);
      if (this.status() === 'cancelled' || !this.bufferedElf()) return false;
      if (connected) {
        return await this.consumeBufferedAfterConnect();
      }
      if (this.rpc.lockConflictUrl()) {
        this.status.set('timeout');
        this.errorDetail.set(this.rpc.errorMessage());
        return false;
      }
      if (Date.now() >= this.deadlineMs) {
        this.status.set('timeout');
        this.remainingSeconds.set(0);
        this.errorDetail.set('Timed out waiting for local emulator after 2 minutes.');
        return false;
      }
      this.status.set('waiting');
      return false;
    } finally {
      this.probeInFlight = false;
    }
  }

  private async consumeBufferedAfterConnect(): Promise<boolean> {
    const entry = this.bufferedElf();
    if (!entry) return false;
    this.status.set('loading');
    const ok = await this.loadIntoConnectedSession(entry.fileName, entry.bytes, entry.handle, this.navigateOnLoad);
    this.bufferedElf.set(null);
    this.status.set('idle');
    this.errorDetail.set(null);
    return ok;
  }

  private async loadIntoConnectedSession(
    fileName: string,
    bytes: Uint8Array,
    handle: BrowserFileHandleLike | null,
    navigateOnLoad: boolean
  ): Promise<boolean> {
    if (this.rpc.observeOnly()) {
      this.rpc.pushToast('Observe mode is read-only: ELF upload disabled', 'neutral');
      return false;
    }
    const breakAtMain = resolveQuickDropBreakAtMain(bytes);
    let ok = await this.board.loadElfFile(fileName, bytes, Core.Cpu0, { breakAtMain });
    if (!ok && breakAtMain && this.rpc.isConnected() && this.board.cpu0ElfName() === fileName) {
      this.rpc.errorMessage.set(null);
      ok = await this.board.loadElfFile(fileName, bytes, Core.Cpu0, { breakAtMain: false });
    }
    if (!ok) return false;

    const wsUrl = this.rpc.serverUrl();
    await this.recentElf.recordLoadedElf({ fileName, core: Core.Cpu0, wsUrl, handle, bytes });
    this.workspace.recordRecentWorkspace({
      id: `elf:${fileName}`,
      name: fileName.replace(/\.(elf|axf|ra8app)$/i, ''),
      path: fileName,
      wsUrl,
      pinned: false,
      modeLabel: 'Dropped ELF',
      artifactSummary: fileName,
    });
    if (navigateOnLoad) {
      await this.router.navigateByUrl('/debug');
    }
    return true;
  }

  private scheduleNextRetry(): void {
    this.clearRetryTimer();
    const delay = Math.min(this.retryIntervalMs, Math.max(50, this.deadlineMs - Date.now()));
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;
      void this.onRetryTick();
    }, delay);
  }

  private clearRetryTimer(): void {
    if (this.retryTimer) {
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
    }
  }
}
