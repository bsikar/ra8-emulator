import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  computed,
  inject,
  signal,
  viewChildren,
} from '@angular/core';
import { CAP_BUILD, CAP_RECOVERY } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BuildStore } from '../../core/stores/build.store';
import { ConsoleStore } from '../../core/stores/console.store';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { type WatchTriggerAction } from '../../features/console/console-model';
import { ConsoleSidebarComponent } from '../../features/console/console-sidebar.component';
import { ConsoleStreamComponent } from '../../features/console/console-stream.component';
import { LogicAnalyzerPaneComponent } from '../../features/logic-analyzer/logic-analyzer-pane.component';
import { RewindTransportBarComponent } from '../../features/rewind/rewind-transport-bar.component';
import { SplitPaneComponent } from '../../shared/ui/split-pane.component';
import {
  DEFAULT_DRAWER_HEIGHT_PX,
  type DrawerTab,
  MIN_DRAWER_HEIGHT_PX,
  WorkbenchLayoutStore,
} from '../workbench-layout.store';
import { BottomDrawerAutoOpenService } from './bottom-drawer-auto-open.service';
import { DrawerBuildPanelComponent } from './drawer-build-panel.component';
import { DrawerProblemsPanelComponent, collectMergedProblems } from './drawer-problems-panel.component';
import { DrawerRewindScrubberComponent } from './drawer-rewind-scrubber.component';
import { DrawerTerminalPanelComponent } from './drawer-terminal-panel.component';

export interface DrawerTabDef {
  id: DrawerTab;
  label: string;
}

export const DRAWER_TABS: readonly DrawerTabDef[] = [
  { id: 'console', label: 'Console / UART' },
  { id: 'build', label: 'Build' },
  { id: 'problems', label: 'Problems' },
  { id: 'terminal', label: 'Terminal' },
  { id: 'rewind', label: 'Rewind' },
  { id: 'logic', label: 'Logic Analyzer' },
];

@Component({
  selector: 'app-bottom-drawer',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [
    SplitPaneComponent,
    ConsoleStreamComponent,
    ConsoleSidebarComponent,
    RewindTransportBarComponent,
    DrawerBuildPanelComponent,
    DrawerProblemsPanelComponent,
    DrawerRewindScrubberComponent,
    DrawerTerminalPanelComponent,
    LogicAnalyzerPaneComponent,
  ],
  host: {
    '[style.height.px]': 'effectiveHeightPx()',
    '(window:resize)': 'onWindowResize()',
  },
  templateUrl: './bottom-drawer.component.html',
  styleUrl: './bottom-drawer.component.css',
})
export class BottomDrawerComponent {
  protected readonly layout = inject(WorkbenchLayoutStore);
  protected readonly autoOpen = inject(BottomDrawerAutoOpenService);
  protected readonly consoleStore = inject(ConsoleStore);
  protected readonly build = inject(BuildStore);
  private readonly editor = inject(WorkspaceEditorStore);
  protected readonly rpc = inject(RpcConnectionStore);

  private readonly tabButtons = viewChildren<ElementRef<HTMLButtonElement>>('tabBtn');
  private dragStartY = 0;
  private dragStartHeight = DEFAULT_DRAWER_HEIGHT_PX;

  protected readonly tabs = DRAWER_TABS;
  protected readonly minHeightPx = MIN_DRAWER_HEIGHT_PX;
  protected readonly maximized = signal<boolean>(false);
  protected readonly dragging = signal<boolean>(false);
  protected readonly viewportHeightPx = signal<number>(
    typeof window !== 'undefined' && window.innerHeight > 0 ? window.innerHeight : 900
  );

  protected readonly maxHeightPx = computed(() =>
    Math.max(MIN_DRAWER_HEIGHT_PX, Math.round(this.viewportHeightPx() * 0.7))
  );

  protected readonly clampedHeightPx = computed(() =>
    this.clampHeight(this.layout.bottomDrawerHeightPx())
  );

  protected readonly effectiveHeightPx = computed(() =>
    this.maximized() ? this.maxHeightPx() : this.clampedHeightPx()
  );

  protected readonly rewindSupported = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_RECOVERY)
  );

  protected readonly buildCapable = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_BUILD)
  );

  protected readonly consoleCount = computed(() => this.consoleStore.entries().length);
  protected readonly problemCount = computed(() =>
    collectMergedProblems(this.build.problems(), this.editor).filter(
      (p) => p.severity === 'error' || p.severity === 'warning'
    ).length
  );

  protected selectTab(tab: DrawerTab): void {
    this.layout.openBottomDrawer(tab);
  }

  protected toggleMaximize(): void {
    this.maximized.update((val) => !val);
  }

  protected closeDrawer(): void {
    this.autoOpen.markExplicitlyClosed();
    if (this.layout.bottomDrawerOpen()) {
      this.layout.toggleBottomDrawer();
    }
  }

  protected onWindowResize(): void {
    if (typeof window !== 'undefined' && window.innerHeight > 0) {
      this.viewportHeightPx.set(window.innerHeight);
    }
  }

  protected onTabKeyDown(event: KeyboardEvent, index: number): void {
    const count = this.tabs.length;
    let nextIndex = -1;
    if (event.key === 'ArrowRight') nextIndex = (index + 1) % count;
    else if (event.key === 'ArrowLeft') nextIndex = (index - 1 + count) % count;
    else if (event.key === 'Home') nextIndex = 0;
    else if (event.key === 'End') nextIndex = count - 1;
    if (nextIndex < 0) return;
    event.preventDefault();
    const nextTab = this.tabs[nextIndex];
    if (!nextTab) return;
    this.selectTab(nextTab.id);
    this.tabButtons()[nextIndex]?.nativeElement.focus();
  }

  protected onResizePointerDown(event: PointerEvent): void {
    if (event.button !== 0) return;
    event.preventDefault();
    if (this.maximized()) {
      this.maximized.set(false);
    }
    this.dragStartY = event.clientY;
    this.dragStartHeight = this.clampedHeightPx();
    this.dragging.set(true);
    const target = event.currentTarget;
    if (target instanceof HTMLElement && typeof target.setPointerCapture === 'function') {
      target.setPointerCapture(event.pointerId);
    }
  }

  protected onResizePointerMove(event: PointerEvent): void {
    if (!this.dragging()) return;
    const next = this.clampHeight(this.dragStartHeight + (this.dragStartY - event.clientY));
    this.layout.bottomDrawerHeightPx.set(next);
  }

  protected onResizePointerUp(event: PointerEvent): void {
    if (!this.dragging()) return;
    this.dragging.set(false);
    const target = event.currentTarget;
    if (target instanceof HTMLElement && typeof target.releasePointerCapture === 'function') {
      try {
        target.releasePointerCapture(event.pointerId);
      } catch (err) {
        void err;
      }
    }
  }

  protected onResizeDoubleClick(): void {
    this.maximized.set(false);
    this.layout.bottomDrawerHeightPx.set(this.clampHeight(DEFAULT_DRAWER_HEIGHT_PX));
  }

  protected onResizeKeyDown(event: KeyboardEvent): void {
    if (event.key === 'ArrowUp') {
      event.preventDefault();
      this.maximized.set(false);
      this.layout.bottomDrawerHeightPx.set(this.clampHeight(this.clampedHeightPx() + 24));
    } else if (event.key === 'ArrowDown') {
      event.preventDefault();
      this.maximized.set(false);
      this.layout.bottomDrawerHeightPx.set(this.clampHeight(this.clampedHeightPx() - 24));
    } else if (event.key === 'Home') {
      event.preventDefault();
      this.maximized.set(false);
      this.layout.bottomDrawerHeightPx.set(this.maxHeightPx());
    } else if (event.key === 'End') {
      event.preventDefault();
      this.maximized.set(false);
      this.layout.bottomDrawerHeightPx.set(MIN_DRAWER_HEIGHT_PX);
    }
  }

  protected onAddRule(evt: { pattern: string; action: WatchTriggerAction; pauseOnMatch: boolean }): void {
    this.consoleStore.addWatchRule(evt);
  }

  protected onRemoveRule(id: string): void {
    this.consoleStore.removeWatchRule(id);
  }

  private clampHeight(px: number): number {
    const safe = Number.isFinite(px) ? Math.round(px) : DEFAULT_DRAWER_HEIGHT_PX;
    return Math.min(this.maxHeightPx(), Math.max(MIN_DRAWER_HEIGHT_PX, safe));
  }
}
