import { inject } from '@angular/core';
import { type CanActivateFn, Router, type Routes } from '@angular/router';
import { WorkbenchLayoutStore } from './workbench/workbench-layout.store';

const consoleIntentGuard: CanActivateFn = () => {
  const layout = inject(WorkbenchLayoutStore);
  const router = inject(Router);
  layout.recordCenterRoute(router.url);
  layout.openBottomDrawer('console');
  return router.parseUrl(layout.lastCenterRoute());
};

export const appRoutes: Routes = [
  { path: '', pathMatch: 'full', redirectTo: 'launch' },
  {
    path: 'launch',
    loadComponent: () => import('./routes/launch.route').then((m) => m.LaunchRouteComponent),
  },
  {
    path: 'open',
    loadComponent: () => import('./routes/open-workspace.route').then((m) => m.OpenWorkspaceRouteComponent),
  },
  {
    path: 'import',
    loadComponent: () => import('./routes/import-archive.route').then((m) => m.ImportArchiveRouteComponent),
  },
  {
    path: 'workspace/new',
    loadComponent: () => import('./routes/new-workspace.route').then((m) => m.NewWorkspaceRouteComponent),
  },
  {
    path: 'connect',
    loadComponent: () => import('./routes/connect.route').then((m) => m.ConnectRouteComponent),
  },
  {
    path: 'editor',
    loadComponent: () => import('./routes/editor.route').then((m) => m.EditorRouteComponent),
  },
  {
    path: 'debug',
    loadComponent: () => import('./routes/debug.route').then((m) => m.DebugRouteComponent),
  },
  {
    path: 'hardware',
    loadComponent: () => import('./routes/hardware.route').then((m) => m.HardwareRouteComponent),
  },
  {
    path: 'targets',
    loadComponent: () => import('./routes/targets.route').then((m) => m.TargetsRouteComponent),
  },
  {
    path: 'rewind',
    loadComponent: () => import('./routes/rewind.route').then((m) => m.RewindRouteComponent),
  },
  {
    path: 'profile',
    loadComponent: () => import('./routes/profile.route').then((m) => m.ProfileRouteComponent),
  },
  {
    path: 'console',
    canActivate: [consoleIntentGuard],
    loadComponent: () => import('./routes/console.route').then((m) => m.ConsoleRouteComponent),
  },
  { path: '**', redirectTo: 'launch' },
];
