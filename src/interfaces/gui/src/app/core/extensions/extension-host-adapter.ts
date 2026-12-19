/**
 * Host adapter bridging sandboxed Web Worker `ra8.*` RPC calls to live
 * Angular stores (`RpcConnectionStore`, `ExecutionStore`, `DebugStore`, `ConsoleStore`).
 */

import { Core } from 'ra8-rpc-client';
import type { RpcConnectionStore } from '../rpc/rpc-connection.store';
import type { ConsoleStore } from '../stores/console.store';
import type { DebugStore } from '../stores/debug.store';
import type { ExecutionStore } from '../stores/execution.store';
import type { ExtensionHostAdapter } from './worker-host';

export interface ExtensionHostAdapterDeps {
  extensionId: string;
  rpc: RpcConnectionStore;
  execution: ExecutionStore;
  debug: DebugStore;
  consoleStore: ConsoleStore;
  onRegisterCommand: (command: string) => void;
  onExecuteCommand: (command: string, args: unknown[]) => Promise<unknown>;
  showMessage: (tone: 'info' | 'warning', text: string) => void;
  postPanelState: (panelId: string, state: unknown) => void;
  onRuntimeError: (detail: string) => void;
}

function toCore(raw: number): Core {
  return raw === Core.Cpu1 ? Core.Cpu1 : Core.Cpu0;
}

function requireWritableSession(rpc: RpcConnectionStore): NonNullable<RpcConnectionStore['activeClient']> {
  const client = rpc.activeClient;
  if (!client) throw new Error('Not connected to an emulator session');
  if (rpc.observeOnly()) throw new Error('Observe mode is read-only');
  return client;
}

export function createExtensionHostAdapter(deps: ExtensionHostAdapterDeps): ExtensionHostAdapter {
  return {
    onRegisterCommand: deps.onRegisterCommand,
    onExecuteCommand: deps.onExecuteCommand,
    showInformationMessage: (text) => deps.showMessage('info', text),
    showWarningMessage: (text) => deps.showMessage('warning', text),
    getExecutionState: () => ({
      connected: deps.rpc.isConnected(),
      executionStatus: deps.execution.executionStatus(),
      activeCore: deps.execution.activeCore(),
      cpu1Attached: deps.execution.cpu1Attached(),
      virtualTimeNs: deps.execution.virtualTimeNs().toString(),
    }),
    readRegisters: async (core) => {
      const targetCore = toCore(core);
      const client = deps.rpc.activeClient;
      if (client) {
        try {
          const live = await client.readExtendedRegisters(targetCore);
          if (live && Object.keys(live).length > 0) return live;
        } catch (err) {
          void err;
        }
      }
      const cached = targetCore === Core.Cpu1 ? deps.debug.cpu1Registers() : deps.debug.cpu0Registers();
      return { ...cached };
    },
    readMemory: async (core, address, length) => {
      const client = deps.rpc.activeClient;
      if (!client) return [];
      const bytes = await client.readMemory(toCore(core), address, length);
      return Array.from(bytes);
    },
    writeMemory: async (core, address, bytes) => {
      const client = requireWritableSession(deps.rpc);
      return client.writeMemory(toCore(core), address, new Uint8Array(bytes));
    },
    step: async (core) => {
      requireWritableSession(deps.rpc);
      await deps.execution.step(toCore(core));
      return { ok: true };
    },
    continue: async () => {
      requireWritableSession(deps.rpc);
      await deps.execution.run();
      return { ok: true };
    },
    pause: async () => {
      requireWritableSession(deps.rpc);
      await deps.execution.pause();
      return { ok: true };
    },
    reset: async () => {
      requireWritableSession(deps.rpc);
      await deps.execution.resetImage();
      return { ok: true };
    },
    sendUart: async (text, core) => {
      requireWritableSession(deps.rpc);
      await deps.consoleStore.sendInput(text, toCore(core));
      return true;
    },
    readUartLog: (limit) => {
      const entries = deps.consoleStore.entries();
      return entries.slice(-limit).map((e) => ({
        id: e.id,
        channel: e.channel,
        direction: e.isInput ? 'tx' : 'rx',
        text: e.text,
        virtualNs: e.virtualNs.toString(),
      }));
    },
    postPanelState: deps.postPanelState,
    onRuntimeError: deps.onRuntimeError,
  };
}
