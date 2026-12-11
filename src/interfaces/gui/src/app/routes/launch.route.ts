import { ChangeDetectionStrategy, Component, OnInit, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { WorkspaceStore } from '../core/stores/workspace.store';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';
import { StartTabComponent } from '../workbench/start/start-tab.component';

@Component({
  selector: 'app-launch-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [StartTabComponent, TonalButtonComponent],
  templateUrl: './launch.route.html',
  styleUrl: './launch.route.css',
})
export class LaunchRouteComponent implements OnInit {
  private readonly router = inject(Router);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly workspace = inject(WorkspaceStore);

  protected readonly dismissedState = signal<boolean>(false);

  public ngOnInit(): void {
    this.dismissedState.set(false);
  }

  protected onStartDismissed(): void {
    if (this.rpc.sessionLoaded()) {
      void this.router.navigateByUrl('/debug');
      return;
    }
    if (this.workspace.hasWorkspaceCap()) {
      void this.router.navigateByUrl('/editor');
      return;
    }
    this.dismissedState.set(true);
  }

  protected showStartPage(): void {
    this.dismissedState.set(false);
  }
}
