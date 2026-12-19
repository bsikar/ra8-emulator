import { parseExtensionKeybinding } from '../../../src/app/core/extensions/extension-keybindings';
import {
  type ExtensionManifest,
  STARTER_EXTENSION_MANIFEST,
} from '../../../src/app/core/extensions/extension-manifest';
import {
  ExtensionWorkerBridge,
  type WorkerLike,
  type WorkerMessageEventLike,
  buildWorkerBootstrapScript,
} from '../../../src/app/core/extensions/worker-host';

function spawnSimulatedWorker(manifest: ExtensionManifest): WorkerLike {
  let terminated = false;
  const selfScope: {
    onmessage: ((event: WorkerMessageEventLike) => void) | null;
    postMessage: (data: unknown) => void;
  } = {
    onmessage: null,
    postMessage: (data: unknown) => {
      queueMicrotask(() => {
        if (!terminated) bridgeWorker.onmessage?.({ data });
      });
    },
  };
  const run = new Function('self', buildWorkerBootstrapScript(manifest)) as (s: typeof selfScope) => void;
  run(selfScope);

  const bridgeWorker: WorkerLike = {
    onmessage: null,
    onerror: null,
    postMessage: (data: unknown) => {
      queueMicrotask(() => {
        if (!terminated) selfScope.onmessage?.({ data });
      });
    },
    terminate: () => {
      terminated = true;
    },
  };
  return bridgeWorker;
}

describe('ExtensionWorkerBridge', () => {
  it('handles missing global Worker cleanly without crashing', async () => {
    const bridge = new ExtensionWorkerBridge({
      manifest: STARTER_EXTENSION_MANIFEST,
      adapter: {},
    });
    await expect(bridge.start()).rejects.toThrow('Web Worker runtime unavailable');
  });

  it('proxies ra8.commands, ra8.window, ra8.debug, and ra8.views over JSON-RPC', async () => {
    const infoLogs: string[] = [];
    const panelUpdates: Array<{ id: string; state: unknown }> = [];
    const bridge = new ExtensionWorkerBridge({
      manifest: STARTER_EXTENSION_MANIFEST,
      workerFactory: (_url, manifest) => spawnSimulatedWorker(manifest),
      adapter: {
        getExecutionState: () => ({
          connected: true,
          executionStatus: 'halted',
          activeCore: 0,
          cpu1Attached: false,
          virtualTimeNs: '42000',
        }),
        readRegisters: () => ({ pc: 0x0200_0044 }),
        readMemory: (_core, _addr, len) => Array<number>(len).fill(0xaa),
        showInformationMessage: (msg) => {
          infoLogs.push(msg);
        },
        postPanelState: (id, state) => {
          panelUpdates.push({ id, state });
        },
      },
    });

    const cmds = await bridge.start();
    expect(cmds).toEqual(['ra8.targetInspector.snapshot']);

    const output = (await bridge.invokeCommand('ra8.targetInspector.snapshot')) as { pc: string };
    expect(output.pc).toBe('0x2000044');
    expect(infoLogs[0]).toContain('halted');
    expect(panelUpdates[0]?.id).toBe('ra8.targetInspector.panel');

    bridge.terminate();
    await expect(bridge.invokeCommand('ra8.targetInspector.snapshot')).rejects.toThrow('not running');
  });

  it('enforces RPC timeouts and terminates hung workers cleanly', async () => {
    let terminatedCalled = false;
    const hungWorker: WorkerLike = {
      onmessage: null,
      onerror: null,
      postMessage: () => undefined,
      terminate: () => {
        terminatedCalled = true;
      },
    };
    const bridge = new ExtensionWorkerBridge({
      manifest: STARTER_EXTENSION_MANIFEST,
      workerFactory: () => hungWorker,
      adapter: {},
      timeoutMs: 25,
    });

    await expect(bridge.start()).rejects.toThrow('timed out');
    expect(terminatedCalled).toBe(true);
  });

  it('proxies ra8.uart and extended ra8.debug calls and parses keybinding chords', async () => {
    const sent: Array<{ text: string; core: number }> = [];
    const written: Array<{ addr: number; bytes: number[] }> = [];
    const steps: number[] = [];
    const manifest: ExtensionManifest = {
      ...STARTER_EXTENSION_MANIFEST,
      id: 'acme.script-api',
      mainSource: [
        'async function activate() {',
        "  await ra8.commands.registerCommand('acme.test', async () => {",
        "    await ra8.uart.send('s', 0);",
        '    const log = await ra8.uart.readLog(5);',
        '    const ok = await ra8.debug.writeMemory(0, 0x22000000, [1, 2, 300]);',
        '    await ra8.debug.step(0);',
        '    return { ok, count: log.length };',
        '  });',
        '}',
      ].join('\n'),
    };
    const bridge = new ExtensionWorkerBridge({
      manifest,
      workerFactory: (_url, m) => spawnSimulatedWorker(m),
      adapter: {
        sendUart: (text, core) => { sent.push({ text, core }); return true; },
        readUartLog: () => [{ id: 1, channel: 8, direction: 'rx', text: 'OK', virtualNs: '10' }],
        writeMemory: (_core, addr, bytes) => { written.push({ addr, bytes }); return true; },
        step: (core) => { steps.push(core); },
      },
    });
    await bridge.start();
    const res = (await bridge.invokeCommand('acme.test')) as { ok: boolean; count: number };
    expect(res).toEqual({ ok: true, count: 1 });
    expect(sent).toEqual([{ text: 's', core: 0 }]);
    expect(written).toEqual([{ addr: 0x22000000, bytes: [1, 2, 44] }]);
    expect(steps).toEqual([0]);
    bridge.terminate();

    expect(parseExtensionKeybinding('Ctrl+Alt+S')).toEqual({ mod: true, alt: true, key: 'S' });
    expect(parseExtensionKeybinding('F9')).toEqual({ key: 'F9' });
    expect(parseExtensionKeybinding('')).toBeUndefined();
  });
});
