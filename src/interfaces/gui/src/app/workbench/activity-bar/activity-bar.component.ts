import {
  ChangeDetectionStrategy,
  Component,
  type ElementRef,
  computed,
  inject,
  signal,
  viewChildren,
} from '@angular/core';
import { Router } from '@angular/router';
import { CAP_RECOVERY, CAP_TARGETS } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { CommandModeStore } from '../../shell/command-mode.store';
import { type ActivityId, WorkbenchLayoutStore } from '../workbench-layout.store';

export interface ActivityBarItem {
  id: ActivityId;
  label: string;
  route: string;
}

@Component({
  selector: 'app-activity-bar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  templateUrl: './activity-bar.component.html',
  styleUrl: './activity-bar.component.css',
})
export class ActivityBarComponent {
  protected readonly layout = inject(WorkbenchLayoutStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly cmdMode = inject(CommandModeStore);
  private readonly router = inject(Router);

  private readonly itemBtns = viewChildren<ElementRef<HTMLButtonElement>>('activityBtn');
  private readonly rovingIndex = signal<number | null>(null);

  protected readonly items = computed<readonly ActivityBarItem[]>(() => {
    const connected = this.rpc.isConnected();
    const list: ActivityBarItem[] = [
      { id: 'explorer', label: 'Explorer', route: '/editor' },
      { id: 'debug', label: 'Debug', route: '/debug' },
      { id: 'hardware', label: 'Hardware', route: '/hardware' },
    ];
    if (connected && this.rpc.hasCapability(CAP_RECOVERY)) {
      list.push({ id: 'rewind', label: 'Rewind', route: '/rewind' });
    }
    if (connected) {
      list.push({ id: 'profile', label: 'Profile', route: '/profile' });
    }
    if (connected && this.rpc.hasCapability(CAP_TARGETS)) {
      list.push({ id: 'targets', label: 'Targets', route: '/targets' });
    }
    return list;
  });

  protected readonly activeTabStopIndex = computed<number>(() => {
    const list = this.items();
    const roving = this.rovingIndex();
    if (roving !== null && roving >= 0 && roving < list.length) {
      return roving;
    }
    const activeIdx = list.findIndex((item) => item.id === this.layout.activeActivity());
    return activeIdx >= 0 ? activeIdx : 0;
  });

  protected selectItem(item: ActivityBarItem, index: number): void {
    this.rovingIndex.set(index);
    this.layout.focusActivity(item.id);
    void this.router.navigateByUrl(item.route);
  }

  protected openExtensions(): void {
    this.cmdMode.extensionsOpen.set(true);
  }

  protected openSettings(): void {
    this.cmdMode.settingsOpen.set(true);
  }

  protected onItemKeyDown(event: KeyboardEvent, index: number): void {
    const list = this.items();
    if (list.length === 0) return;
    let nextIndex: number | null = null;
    if (event.key === 'ArrowDown') {
      nextIndex = (index + 1) % list.length;
    } else if (event.key === 'ArrowUp') {
      nextIndex = (index - 1 + list.length) % list.length;
    } else if (event.key === 'Home') {
      nextIndex = 0;
    } else if (event.key === 'End') {
      nextIndex = list.length - 1;
    }
    if (nextIndex === null) return;
    event.preventDefault();
    this.rovingIndex.set(nextIndex);
    this.itemBtns()[nextIndex]?.nativeElement.focus();
  }
}
