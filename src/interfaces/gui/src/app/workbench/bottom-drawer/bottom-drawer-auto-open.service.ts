import { Injectable, OnDestroy, effect, inject } from '@angular/core';
import { Subscription } from 'rxjs';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BuildStore } from '../../core/stores/build.store';
import { WorkbenchLayoutStore } from '../workbench-layout.store';

@Injectable({ providedIn: 'root' })
export class BottomDrawerAutoOpenService implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly build = inject(BuildStore);
  private readonly layout = inject(WorkbenchLayoutStore);
  private readonly subs = new Subscription();

  private autoOpenedThisSession = false;
  private userClosedThisSession = false;
  private lastOpen = this.layout.bottomDrawerOpen();
  private lastBuildStatus = this.build.status();

  constructor() {
    this.subs.add(this.rpc.connected$.subscribe(() => this.resetSession()));
    this.subs.add(this.rpc.disconnected$.subscribe(() => this.resetSession()));
    this.subs.add(this.rpc.sessionChanged$.subscribe(() => this.resetSession()));
    this.subs.add(
      this.rpc.uart$.subscribe((evt) => {
        if (evt.bytes.length === 0) return;
        if (this.layout.bottomDrawerOpen()) {
          this.autoOpenedThisSession = true;
          return;
        }
        if (this.userClosedThisSession || this.autoOpenedThisSession) return;
        this.autoOpenedThisSession = true;
        this.layout.openBottomDrawer('console');
      })
    );

    try {
      effect(() => {
        const open = this.layout.bottomDrawerOpen();
        if (this.lastOpen && !open) {
          this.userClosedThisSession = true;
        }
        this.lastOpen = open;
      });
      effect(() => {
        const nextStatus = this.build.status();
        if (this.lastBuildStatus === 'building' && nextStatus === 'failed' && !this.layout.bottomDrawerOpen()) {
          this.layout.openBottomDrawer(this.build.errorCount() > 0 ? 'problems' : 'build');
        }
        this.lastBuildStatus = nextStatus;
      });
    } catch (err) {
      void err;
    }
  }

  public markExplicitlyClosed(): void {
    this.userClosedThisSession = true;
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
  }

  private resetSession(): void {
    this.autoOpenedThisSession = false;
    this.userClosedThisSession = false;
  }
}
