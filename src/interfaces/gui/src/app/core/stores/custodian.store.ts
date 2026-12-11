import { Injectable, NgZone, OnDestroy, computed, inject, signal } from '@angular/core';
import {
  CAP_CUSTODIAN,
  Core,
  type CustodianBoardEntry,
  type CustodianLeaseView,
  Topic,
} from 'ra8-rpc-client';
import { Subscription } from 'rxjs';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';

function parseIsoRemainingSeconds(expiresAt: string | undefined): number {
  if (!expiresAt) return 0;
  const ms = Date.parse(expiresAt);
  if (!Number.isFinite(ms)) return 0;
  return Math.max(0, Math.floor((ms - Date.now()) / 1000));
}

function normalizeBoardEntry(raw: CustodianBoardEntry): CustodianBoardEntry {
  const boardId = raw.board_id ?? raw.BoardID ?? '';
  const pascalLease = raw.Lease;
  const lease: CustodianLeaseView | null = raw.lease ?? (pascalLease?.ID
    ? {
        board_id: boardId,
        lease_id: pascalLease.ID,
        generation: pascalLease.Generation ?? 0,
        expires_at: pascalLease.ExpiresAt ?? '',
        holder: pascalLease.Holder,
      }
    : null);
  const waiters = (raw.waiters ?? raw.Queue ?? []).map((w) => ({
    ...w,
    waiter_id: w.waiter_id ?? w.id ?? w.ID,
    who: w.who ?? w.owner ?? w.Holder,
  }));
  return {
    ...raw,
    board_id: boardId,
    state: raw.state ?? raw.status ?? raw.Phase,
    version: raw.version ?? raw.Version,
    holder: lease?.holder ?? raw.holder ?? raw.owner,
    lease_id: lease?.lease_id ?? raw.lease_id,
    generation: lease?.generation ?? raw.generation,
    expires_at: lease?.expires_at ?? raw.expires_at,
    lease,
    waiters,
  };
}

@Injectable({ providedIn: 'root' })
export class CustodianStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly ngZone = inject(NgZone);
  private readonly subs = new Subscription();
  private countdownTimer: ReturnType<typeof setInterval> | null = null;

  public readonly hasCustodianCap = computed(() => (this.rpc.serverCaps() & CAP_CUSTODIAN) !== 0);
  public readonly boards = signal<CustodianBoardEntry[]>([]);
  public readonly activeLease = signal<CustodianLeaseView | null>(null);
  public readonly drawerOpen = signal<boolean>(false);
  public readonly takeoverBoard = signal<string | null>(null);
  public readonly busy = signal<boolean>(false);
  public readonly errorMessage = signal<string | null>(null);
  public readonly remainingSeconds = signal<number>(0);

  constructor() {
    this.subs.add(this.rpc.connected$.subscribe(() => void this.onConnected()));
    this.subs.add(this.rpc.disconnected$.subscribe(() => this.resetState()));
    this.subs.add(this.rpc.custodianEvent$.subscribe(() => {
      if (this.hasCustodianCap()) void this.refreshOverview();
    }));
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
    this.stopCountdown();
  }

  public openDrawer(): void {
    if (!this.hasCustodianCap()) return;
    this.drawerOpen.set(true);
    void this.refreshOverview();
  }

  public closeDrawer(): void {
    this.drawerOpen.set(false);
    this.takeoverBoard.set(null);
  }

  public toggleDrawer(): void {
    if (this.drawerOpen()) this.closeDrawer();
    else this.openDrawer();
  }

  public openTakeover(boardId: string): void {
    this.errorMessage.set(null);
    this.takeoverBoard.set(boardId);
  }

  public closeTakeover(): void {
    this.takeoverBoard.set(null);
  }

  public async refreshOverview(boardId = ''): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap()) return;
    this.busy.set(true);
    try {
      const res = await client.custodianOverview(boardId);
      const list = Array.isArray(res.boards) ? res.boards.map(normalizeBoardEntry) : [];
      this.boards.set(list);
      this.syncActiveLeaseFromBoards(list);
      this.errorMessage.set(null);
    } catch (err) {
      this.errorMessage.set(err instanceof Error ? err.message : String(err));
    } finally {
      this.busy.set(false);
    }
  }

  public async takeBoard(
    boardId: string,
    durationSeconds = 1200,
    why = 'interactive debug',
    haltPreservedHuman = true,
  ): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap() || this.rpc.observeOnly()) return false;
    this.busy.set(true);
    this.errorMessage.set(null);
    try {
      const lease = await client.custodianTake({ boardId, durationSeconds, why, haltPreservedHuman });
      this.activeLease.set(lease);
      this.remainingSeconds.set(parseIsoRemainingSeconds(lease.expires_at) || durationSeconds);
      this.startCountdown();
      this.takeoverBoard.set(null);
      await this.refreshOverview();
      this.rpc.pushToast(`Acquired lease on ${lease.board_id}`, 'neutral');
      return true;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.errorMessage.set(msg);
      this.rpc.pushToast(`Takeover failed: ${msg}`, 'fault');
      return false;
    } finally {
      this.busy.set(false);
    }
  }

  public async extendLease(boardId: string, durationSeconds = 900): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap() || this.rpc.observeOnly()) return false;
    this.busy.set(true);
    try {
      const lease = await client.custodianExtend({ boardId, durationSeconds });
      this.activeLease.set(lease);
      this.remainingSeconds.set(parseIsoRemainingSeconds(lease.expires_at) || durationSeconds);
      this.startCountdown();
      await this.refreshOverview();
      this.rpc.pushToast(`Extended lease on ${boardId}`, 'neutral');
      return true;
    } catch (err) {
      this.errorMessage.set(err instanceof Error ? err.message : String(err));
      return false;
    } finally {
      this.busy.set(false);
    }
  }

  public async releaseLease(boardId: string): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap() || this.rpc.observeOnly()) return false;
    this.busy.set(true);
    try {
      const ok = await client.custodianRelease(boardId);
      if (ok) {
        if (this.activeLease()?.board_id === boardId) {
          this.activeLease.set(null);
          this.remainingSeconds.set(0);
          this.stopCountdown();
        }
        await this.refreshOverview();
        this.rpc.pushToast(`Released lease on ${boardId}`, 'neutral');
      }
      return ok;
    } catch (err) {
      this.errorMessage.set(err instanceof Error ? err.message : String(err));
      return false;
    } finally {
      this.busy.set(false);
    }
  }

  public async cancelWait(boardId: string, waiterId: string, expectedVersion: number): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap() || this.rpc.observeOnly()) return false;
    this.busy.set(true);
    try {
      const ok = await client.custodianCancelWait({ boardId, waiterId, expectedVersion });
      if (ok) await this.refreshOverview();
      return ok;
    } catch (err) {
      this.errorMessage.set(err instanceof Error ? err.message : String(err));
      return false;
    } finally {
      this.busy.set(false);
    }
  }

  private async onConnected(): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasCustodianCap()) return;
    try {
      await client.subscribe(Core.Cpu0, Topic.CustodianEvent, 0);
    } catch (err) {
      this.rpc.noteOptionalError(err, 'Custodian event subscription unavailable');
    }
    await this.refreshOverview();
  }

  private syncActiveLeaseFromBoards(list: CustodianBoardEntry[]): void {
    const current = this.activeLease();
    if (!current) return;
    const match = list.find((b) => b.board_id === current.board_id);
    const nextLease = match?.lease ?? (match?.lease_id ? {
      board_id: match.board_id,
      lease_id: match.lease_id,
      generation: match.generation ?? current.generation,
      expires_at: match.expires_at ?? current.expires_at,
    } : null);
    if (nextLease && nextLease.lease_id === current.lease_id) {
      this.activeLease.set(nextLease);
      this.remainingSeconds.set(parseIsoRemainingSeconds(nextLease.expires_at));
    }
  }

  private tickCountdown(): void {
    const lease = this.activeLease();
    if (!lease) {
      if (this.remainingSeconds() !== 0) this.remainingSeconds.set(0);
      this.stopCountdown();
      return;
    }
    this.remainingSeconds.set(parseIsoRemainingSeconds(lease.expires_at));
  }

  private startCountdown(): void {
    if (this.countdownTimer !== null) return;
    this.ngZone.runOutsideAngular(() => {
      this.countdownTimer = setInterval(() => {
        this.ngZone.run(() => this.tickCountdown());
      }, 1000);
    });
  }

  private stopCountdown(): void {
    if (this.countdownTimer === null) return;
    clearInterval(this.countdownTimer);
    this.countdownTimer = null;
  }

  private resetState(): void {
    this.stopCountdown();
    this.boards.set([]);
    this.activeLease.set(null);
    this.drawerOpen.set(false);
    this.takeoverBoard.set(null);
    this.remainingSeconds.set(0);
    this.errorMessage.set(null);
  }
}
