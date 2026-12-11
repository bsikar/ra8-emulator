import { Injectable, OnDestroy, computed, inject, signal } from '@angular/core';
import { Subscription } from 'rxjs';
import {
  CAP_TARGETS,
  TargetAction,
  type TargetEntry,
  type TargetProgressEvent,
  type TargetSelection,
} from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';

export function targetKeyFor(entry: TargetEntry): string {
  const t = entry.target;
  return `${t.host_id}:${t.probe_id}:${t.board_id}:${t.disambiguation}`;
}

function parseProgressPct(jsonText: string): number | null {
  try {
    const parsed: unknown = JSON.parse(jsonText);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const rec = parsed as Record<string, unknown>;
    const raw = typeof rec['pct'] === 'number' ? rec['pct'] : rec['percent'];
    if (typeof raw !== 'number' || !Number.isFinite(raw)) return null;
    return Math.max(0, Math.min(100, Math.round(raw)));
  } catch (err) {
    void err;
    return null;
  }
}

@Injectable({ providedIn: 'root' })
export class TargetsStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly subs = new Subscription();

  public readonly targets = signal<TargetEntry[]>([]);
  public readonly selectedKey = signal<string>('local');
  public readonly loading = signal<boolean>(false);
  public readonly flashing = signal<boolean>(false);
  public readonly flashProgressPct = signal<number>(0);
  public readonly flashStage = signal<string>('');
  public readonly progressLog = signal<string[]>([]);
  public readonly lastActionResult = signal<string>('');

  public readonly hasTargetsCap = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_TARGETS)
  );

  public readonly selectedTarget = computed<TargetEntry | null>(() => {
    const key = this.selectedKey();
    if (key === 'local') return null;
    return this.targets().find((entry) => targetKeyFor(entry) === key) ?? null;
  });

  public readonly activeTargetLabel = computed<string>(() => {
    const chosen = this.selectedTarget();
    if (!chosen) return 'Local Emulator';
    return `${chosen.target.vendor} ${chosen.target.model}`.trim() || chosen.target.board_id;
  });

  constructor() {
    this.subs.add(this.rpc.targetProgress$.subscribe((ev) => this.handleProgress(ev)));
    this.subs.add(this.rpc.disconnected$.subscribe(() => this.handleDisconnect()));
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
  }

  public selectTarget(key: string): void {
    this.selectedKey.set(key || 'local');
  }

  public async refresh(): Promise<TargetEntry[]> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasTargetsCap()) {
      this.targets.set([]);
      return [];
    }
    this.loading.set(true);
    try {
      const res = await client.targetsList();
      this.targets.set(res.targets);
      return res.targets;
    } catch (err) {
      this.rpc.reportError('List targets failed', err);
      return [];
    } finally {
      this.loading.set(false);
    }
  }

  public async reserve(entry: TargetEntry): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || this.rpc.observeOnly()) return false;
    try {
      const ok = await client.targetsReserve(this.toSelection(entry));
      await this.refresh();
      this.rpc.pushToast(ok ? 'Target reserved' : 'Reserve refused', ok ? 'neutral' : 'fault');
      return ok;
    } catch (err) {
      this.rpc.reportError('Target reserve failed', err);
      return false;
    }
  }

  public async release(): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || this.rpc.observeOnly()) return false;
    try {
      const ok = await client.targetsRelease();
      await this.refresh();
      this.rpc.pushToast(ok ? 'Target released' : 'Release refused', 'neutral');
      return ok;
    } catch (err) {
      this.rpc.reportError('Target release failed', err);
      return false;
    }
  }

  public async perform(entry: TargetEntry, operation: string): Promise<string | null> {
    const client = this.rpc.activeClient;
    if (!client || this.rpc.observeOnly()) return null;
    const actionMap: Record<string, TargetAction> = {
      registers: TargetAction.Registers,
      halt: TargetAction.Halt,
      step: TargetAction.Step,
      resume: TargetAction.Resume,
      flash: TargetAction.Flash,
      reset: TargetAction.Reset,
    };
    const action = actionMap[operation.trim().toLowerCase()];
    if (action === undefined) {
      this.rpc.pushToast(`Unsupported target operation: ${operation}`, 'fault');
      return null;
    }
    try {
      const out = await client.targetsPerform({ ...this.toSelection(entry), action });
      this.lastActionResult.set(out);
      this.rpc.pushToast(`Target ${operation} complete`, 'neutral');
      return out;
    } catch (err) {
      this.rpc.reportError(`Target ${operation} failed`, err);
      return null;
    }
  }

  public async flashElfBytes(
    entry: TargetEntry,
    bytes: Uint8Array,
    opts: { reset: boolean; uart: boolean }
  ): Promise<string | null> {
    const client = this.rpc.activeClient;
    if (!client || this.rpc.observeOnly()) return null;
    this.flashing.set(true);
    this.flashProgressPct.set(0);
    this.flashStage.set('uploading');
    this.progressLog.set([`Starting ELF upload (${bytes.length} bytes)...`]);
    try {
      const res = await client.targetFlashElf(this.toSelection(entry), bytes, opts, (sent, total) => {
        const pct = total > 0 ? Math.round((sent / total) * 100) : 0;
        this.flashProgressPct.set(pct);
      });
      this.flashStage.set('complete');
      this.flashProgressPct.set(100);
      this.lastActionResult.set(res);
      this.appendLog(`Complete: ${res}`);
      this.rpc.pushToast('Target flashed successfully', 'neutral');
      return res;
    } catch (err) {
      this.flashStage.set('failed');
      const msg = err instanceof Error ? err.message : String(err);
      this.appendLog(`Failed: ${msg}`);
      this.rpc.reportError('Target flash failed', err);
      return null;
    } finally {
      this.flashing.set(false);
    }
  }

  public async flashWorkspaceReceipt(
    entry: TargetEntry,
    receipt: string,
    opts: { reset: boolean; uart: boolean }
  ): Promise<string | null> {
    const client = this.rpc.activeClient;
    if (!client || this.rpc.observeOnly()) return null;
    this.flashing.set(true);
    this.flashProgressPct.set(10);
    this.flashStage.set('flashing');
    this.progressLog.set([`Flashing workspace ELF receipt: ${receipt}`]);
    try {
      const res = await client.targetFlashReceipt({ ...this.toSelection(entry), receipt, ...opts });
      this.flashStage.set('complete');
      this.flashProgressPct.set(100);
      this.lastActionResult.set(res);
      this.appendLog(`Complete: ${res}`);
      this.rpc.pushToast('Workspace ELF flashed to target', 'neutral');
      return res;
    } catch (err) {
      this.flashStage.set('failed');
      const msg = err instanceof Error ? err.message : String(err);
      this.appendLog(`Failed: ${msg}`);
      this.rpc.reportError('Workspace target flash failed', err);
      return null;
    } finally {
      this.flashing.set(false);
    }
  }

  private toSelection(entry: TargetEntry): TargetSelection {
    const t = entry.target;
    return {
      hostId: t.host_id,
      probeId: t.probe_id,
      boardId: t.board_id,
      generation: BigInt(entry.generation),
      disambiguation: t.disambiguation,
    };
  }

  private handleProgress(ev: TargetProgressEvent): void {
    this.flashStage.set(ev.stage);
    const pct = parseProgressPct(ev.json);
    if (pct !== null) this.flashProgressPct.set(pct);
    this.appendLog(`[${ev.stage}] ${ev.json}`.trim());
  }

  private handleDisconnect(): void {
    this.targets.set([]);
    this.selectedKey.set('local');
    this.flashing.set(false);
  }

  private appendLog(line: string): void {
    this.progressLog.update((prev) => [...prev.slice(-99), line]);
  }
}
