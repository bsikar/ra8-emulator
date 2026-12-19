/** Ephemeral sandboxed Quick Script runner sharing the `ExtensionWorkerBridge` security boundary. */

import type { ExtensionManifest } from './extension-manifest';
import type { ExtensionHostAdapter, WorkerFactory } from './worker-host';

export interface QuickScriptResult {
  ok: boolean;
  result?: unknown;
  error?: string;
  durationMs: number;
}

export function buildQuickScriptManifest(source: string): ExtensionManifest {
  return {
    id: 'ra8.quick-script',
    name: 'quick-script',
    publisher: 'ra8',
    displayName: 'Quick Script',
    version: '0.0.1',
    description: 'Ephemeral sandboxed quick script runner.',
    activationEvents: ['onCommand:__quick.run'],
    contributes: {
      commands: [{ command: '__quick.run', title: 'Run Quick Script' }],
      keybindings: [],
      panels: [],
    },
    mainSource:
      `async function activate() {\n` +
      `  await ra8.commands.registerCommand('__quick.run', async () => {\n${source}\n  });\n}\n`,
  };
}

export async function executeQuickScriptInWorker(options: {
  source: string;
  adapter: ExtensionHostAdapter;
  workerFactory?: WorkerFactory;
  timeoutMs: number;
  onError: (msg: string) => void;
}): Promise<QuickScriptResult> {
  const startMs = Date.now();
  const { ExtensionWorkerBridge } = await import('./worker-host');
  const bridge = new ExtensionWorkerBridge({
    manifest: buildQuickScriptManifest(options.source),
    adapter: options.adapter,
    workerFactory: options.workerFactory,
    timeoutMs: Math.max(options.timeoutMs, 10_000),
  });
  try {
    await bridge.start();
    const result = await bridge.invokeCommand('__quick.run', []);
    return { ok: true, result, durationMs: Math.max(0, Date.now() - startMs) };
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    options.onError(msg);
    return { ok: false, error: msg, durationMs: Math.max(0, Date.now() - startMs) };
  } finally {
    bridge.terminate();
  }
}
