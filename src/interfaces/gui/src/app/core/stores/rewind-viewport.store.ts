import { Injectable, OnDestroy, effect, inject, signal } from '@angular/core';
import { Subscription } from 'rxjs';
import { CAP_RECOVERY, Core, type RewindViewportResult } from 'ra8-rpc-client';
import { RpcConnectionStore, isExpectedRefusal } from '../rpc/rpc-connection.store';
import { ExecutionStore } from './execution.store';
import { RewindStore } from './rewind.store';

@Injectable({ providedIn: 'root' })
export class RewindViewportStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly execution = inject(ExecutionStore);
  private readonly rewind = inject(RewindStore);
  private readonly subs = new Subscription();

  public readonly viewport = signal<RewindViewportResult | null>(null);
  public readonly loading = signal<boolean>(false);

  constructor() {
    effect(() => {
      const branches = this.rewind.branches();
      const loaded = this.rpc.sessionLoaded();
      const connected = this.rpc.isConnected();
      const cap = this.rpc.hasCapability(CAP_RECOVERY);
      if (!connected || !loaded || !cap || branches.length === 0) {
        this.viewport.set(null);
        return;
      }
      void this.refreshViewport();
    });

    this.subs.add(this.rpc.disconnected$.subscribe(() => this.viewport.set(null)));
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
  }

  public async refreshViewport(maxTicks = 256): Promise<RewindViewportResult | null> {
    const client = this.rpc.activeClient;
    if (!client || !this.rpc.isConnected() || !this.rpc.sessionLoaded()) return null;
    this.loading.set(true);
    try {
      const result = await client.rewindViewportQuery({ useActiveBranch: true, maxTicks });
      this.viewport.set(result);
      return result;
    } catch (err) {
      if (!isExpectedRefusal(err)) {
        this.rpc.noteOptionalError(err, 'Rewind viewport query');
      }
      return null;
    } finally {
      this.loading.set(false);
    }
  }

  public async stepBack(core: Core = Core.Cpu0): Promise<boolean> {
    if (this.rpc.observeOnly()) {
      this.rpc.pushToast('Observe mode is read-only: Step Back disabled', 'neutral');
      return false;
    }
    const client = this.rpc.activeClient;
    if (!client || !this.rpc.isConnected() || !this.rpc.sessionLoaded()) return false;
    try {
      const ok = await client.stepBack(core);
      if (ok) {
        this.execution.inspectionEpoch.update((n) => n + 1);
        await this.rewind.refreshBranches();
        await this.refreshViewport();
      }
      return ok;
    } catch (err) {
      this.rpc.reportError('Step back failed', err);
      return false;
    }
  }
}
