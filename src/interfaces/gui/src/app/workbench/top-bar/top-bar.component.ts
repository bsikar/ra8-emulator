import { ChangeDetectionStrategy, Component, computed, effect, inject, input, output, signal } from '@angular/core';
import { CAP_BUILD } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BoardStore } from '../../core/stores/board.store';
import { BuildStore } from '../../core/stores/build.store';
import { DebugStore } from '../../core/stores/debug.store';
import { ExecutionStore } from '../../core/stores/execution.store';
import type { RecentElfEntry } from '../../core/stores/recent-elf-db';
import { RecentElfStore } from '../../core/stores/recent-elf.store';
import { TargetsStore } from '../../core/stores/targets.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../../shared/ui/status-dot.component';
import { CommandModeStore, type TopMenuId, formatShortcut } from '../../shell/command-mode.store';
import { WorkbenchLayoutStore } from '../workbench-layout.store';
import { TopBarLeasePillComponent } from './top-bar-lease-pill.component';
import { TopBarRunConfigComponent } from './top-bar-run-config.component';

function formatHostLabel(url: string): string {
  const clean = url.replace(/^wss?:\/\//i, '').replace(/\/+$/, '');
  return clean || 'Offline';
}

@Component({
  selector: 'app-top-bar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, StatusDotComponent, TopBarRunConfigComponent, TopBarLeasePillComponent],
  host: {
    '(document:click)': 'runConfigOpen.set(false)',
  },
  templateUrl: './top-bar.component.html',
  styleUrl: './top-bar.component.css',
})
export class TopBarComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly debug = inject(DebugStore);
  protected readonly board = inject(BoardStore);
  protected readonly build = inject(BuildStore);
  protected readonly targets = inject(TargetsStore);
  protected readonly recentElf = inject(RecentElfStore);
  protected readonly cmdMode = inject(CommandModeStore);
  protected readonly layout = inject(WorkbenchLayoutStore);

  public readonly connectionOpen = input<boolean>(false);
  public readonly rightAuxSuppressed = input<boolean>(false);
  public readonly toggleConnectionPopover = output<void>();

  constructor() {
    effect(() => {
      if (this.connectionOpen() || (!this.rpc.isConnected() && !this.loadedElfName())) {
        this.runConfigOpen.set(false);
      }
    });
  }

  protected readonly commandChordLabel = formatShortcut({ mod: true, key: 'k' });
  protected readonly sidebarChordLabel = formatShortcut({ mod: true, key: 'b' });
  protected readonly drawerChordLabel = formatShortcut({ mod: true, key: 'j' });
  protected readonly rightAuxChordLabel = formatShortcut({ mod: true, alt: true, key: 'b' });

  protected readonly statusTone = computed(() =>
    this.rpc.isConnected() ? ('nominal' as const) : this.rpc.errorMessage() ? ('fault' as const) : ('muted' as const)
  );

  protected readonly hostLabel = computed(() =>
    this.rpc.isConnected() ? formatHostLabel(this.rpc.serverUrl()) : 'Offline'
  );

  protected readonly loadedElfName = computed(
    () => this.board.cpu0ElfName() ?? this.board.cpu1ElfName() ?? null
  );

  protected readonly canControlTarget = computed(
    () => this.rpc.isConnected() && this.rpc.sessionLoaded() && !this.rpc.observeOnly()
  );
  protected readonly canBuild = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_BUILD) && !this.rpc.observeOnly()
  );
  protected readonly runConfigOpen = signal<boolean>(false);
  protected readonly targetChipLabel = computed(() =>
    this.targets.selectedKey() !== 'local'
      ? this.targets.activeTargetLabel()
      : (this.loadedElfName() ?? (this.rpc.isConnected() && this.rpc.sessionLoaded() ? 'Target Loaded' : 'No ELF'))
  );

  protected toggleHamburger(event: Event): void {
    event.stopPropagation();
    const next = !this.cmdMode.menuDropdownOpen();
    this.cmdMode.menuDropdownOpen.set(next);
    if (next && !this.cmdMode.activeMenu()) {
      this.cmdMode.activeMenu.set('file');
    } else if (!next) {
      this.cmdMode.activeMenu.set(null);
    }
  }

  protected openSubmenu(menuId: TopMenuId): void {
    this.cmdMode.activeMenu.set(menuId);
  }

  protected toggleSubmenu(event: Event, menuId: TopMenuId): void {
    event.stopPropagation();
    this.cmdMode.activeMenu.set(menuId);
  }

  protected onMenuKeyDown(event: KeyboardEvent, menuId: TopMenuId): void {
    const menus = this.cmdMode.menus();
    const idx = menus.findIndex((m) => m.id === menuId);
    if (idx < 0) return;
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      this.cmdMode.activeMenu.set(menus[(idx + 1) % menus.length]!.id);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      this.cmdMode.activeMenu.set(menus[(idx - 1 + menus.length) % menus.length]!.id);
    } else if (event.key === 'ArrowRight') {
      event.preventDefault();
      this.cmdMode.activeMenu.set(menuId);
    } else if (event.key === 'Escape') {
      event.preventDefault();
      this.cmdMode.menuDropdownOpen.set(false);
      this.cmdMode.activeMenu.set(null);
    }
  }

  protected openRecentFromMenu(entry: RecentElfEntry): void {
    this.cmdMode.menuDropdownOpen.set(false);
    this.cmdMode.activeMenu.set(null);
    void this.recentElf.openRecent(entry);
  }

  protected onTargetChipClick(event: Event): void {
    event.stopPropagation();
    if (this.loadedElfName() || this.rpc.isConnected()) {
      if (this.connectionOpen()) {
        this.toggleConnectionPopover.emit();
        this.runConfigOpen.set(true);
        return;
      }
      this.runConfigOpen.update((v) => !v);
      return;
    }
    this.toggleConnectionPopover.emit();
  }

  protected triggerBuild(): void {
    this.layout.openBottomDrawer('build');
    void this.build.startBuild();
  }

  protected toggleRunPause(): void {
    if (this.execution.isRunning()) {
      void this.execution.pause();
    } else {
      void this.execution.run();
    }
  }

  protected stepOver(): void {
    void this.execution.stepOver(this.debug.activeCore());
  }

  protected stepInto(): void {
    void this.execution.step(this.debug.activeCore());
  }

  protected stepOut(): void {
    void this.execution.stepOut(this.debug.activeCore());
  }
}
