import { ChangeDetectionStrategy, Component, inject } from '@angular/core';
import { Router } from '@angular/router';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { BoardStore } from '../core/stores/board.store';
import { RecentElfStore } from '../core/stores/recent-elf.store';
import { WorkspaceStore } from '../core/stores/workspace.store';
import {
  LaunchNewWorkspaceDialogComponent,
  type NewWorkspacePayload,
} from '../features/launch/launch-new-workspace-dialog.component';
import { createWorkspaceSession } from '../features/launch/workspace-launch-actions';

@Component({
  selector: 'app-new-workspace-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [LaunchNewWorkspaceDialogComponent],
  template: `
    <app-launch-new-workspace-dialog
      [open]="true"
      [standalone]="true"
      [defaultWsUrl]="rpc.serverUrl()"
      (closed)="goBack()"
      (created)="onCreated($event)"
    />
  `,
})
export class NewWorkspaceRouteComponent {
  private readonly router = inject(Router);
  protected readonly rpc = inject(RpcConnectionStore);
  private readonly board = inject(BoardStore);
  private readonly workspace = inject(WorkspaceStore);
  private readonly recentElf = inject(RecentElfStore);

  protected goBack(): void {
    void this.router.navigateByUrl('/launch');
  }

  protected async onCreated(payload: NewWorkspacePayload): Promise<void> {
    const { targetRoute } = await createWorkspaceSession(payload, {
      rpc: this.rpc,
      board: this.board,
      workspace: this.workspace,
      recentElf: this.recentElf,
    });
    await this.router.navigateByUrl(targetRoute ?? '/launch');
  }
}
