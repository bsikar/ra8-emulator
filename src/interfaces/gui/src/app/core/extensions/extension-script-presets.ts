/** Built-in Quick Script presets and `ra8.*` sandbox API documentation for Scripts & Extensions. */

export interface QuickScriptPreset {
  id: string;
  label: string;
  suggestedName: string;
  code: string;
}

export interface ScriptApiDocEntry {
  sig: string;
  desc: string;
}

export const QUICK_SCRIPT_PRESETS: readonly QuickScriptPreset[] = [
  {
    id: 'regs-snapshot',
    label: 'Register & Stack Snapshot',
    suggestedName: 'reg-snapshot',
    code: [
      'const exec = await ra8.debug.getExecutionState();',
      'const regs = await ra8.debug.readRegisters(exec.activeCore);',
      'const hex = (v) => (typeof v === "number" ? "0x" + (v >>> 0).toString(16).padStart(8, "0") : "—");',
      'const summary = {',
      '  core: exec.activeCore,',
      '  status: exec.executionStatus,',
      '  pc: hex(regs.pc),',
      '  sp: hex(regs.sp),',
      '  lr: hex(regs.lr),',
      '  xpsr: hex(regs.xpsr),',
      '};',
      'await ra8.window.showInformationMessage(`PC ${summary.pc} · SP ${summary.sp}`);',
      'return summary;',
    ].join('\n'),
  },
  {
    id: 'uart-command',
    label: 'UART Command & Check',
    suggestedName: 'uart-check',
    code: [
      "await ra8.uart.send('s', 0);",
      'await new Promise((r) => setTimeout(r, 150));',
      'const log = await ra8.uart.readLog(10);',
      "const rx = log.filter((entry) => entry.direction === 'rx').map((entry) => entry.text);",
      'await ra8.window.showInformationMessage(`Read ${rx.length} UART RX lines`);',
      'return { rxCount: rx.length, lines: rx };',
    ].join('\n'),
  },
  {
    id: 'memory-peek',
    label: 'Memory Hex Peek',
    suggestedName: 'mem-peek',
    code: [
      'const addr = 0x22000000;',
      'const bytes = await ra8.debug.readMemory(0, addr, 64);',
      'const words = [];',
      'for (let i = 0; i + 3 < bytes.length; i += 4) {',
      '  const w = (bytes[i] | (bytes[i + 1] << 8) | (bytes[i + 2] << 16) | (bytes[i + 3] << 24)) >>> 0;',
      '  words.push("0x" + w.toString(16).padStart(8, "0"));',
      '}',
      'return { address: "0x" + addr.toString(16), wordCount: words.length, words };',
    ].join('\n'),
  },
];

export const RA8_SCRIPT_API_DOCS: readonly ScriptApiDocEntry[] = [
  { sig: 'ra8.debug.getExecutionState()', desc: 'Connection, status, activeCore, cpu1Attached, virtualTimeNs' },
  { sig: 'ra8.debug.readRegisters(core = 0)', desc: 'Reads live core registers (falls back to cached snapshot offline)' },
  { sig: 'ra8.debug.readMemory(core, addr, len)', desc: 'Reads up to 4096 bytes as number[]' },
  { sig: 'ra8.debug.writeMemory(core, addr, bytes)', desc: 'Writes up to 4096 bytes (Full Control only)' },
  { sig: 'ra8.debug.step(core = 0)', desc: 'Steps one instruction (Full Control only)' },
  { sig: 'ra8.debug.continue(core = 0) / pause(core = 0)', desc: 'Resumes or pauses target execution' },
  { sig: 'ra8.debug.reset()', desc: 'Resets active target image' },
  { sig: 'ra8.uart.send(text, core = 0)', desc: 'Transmits a UART line to the target' },
  { sig: 'ra8.uart.readLog(limit = 50)', desc: 'Returns latest RX/TX console rows (max 200)' },
  { sig: 'ra8.window.showInformationMessage(msg)', desc: 'Logs message & shows status toast' },
  { sig: 'ra8.window.showWarningMessage(msg)', desc: 'Logs warning & shows fault toast' },
  { sig: 'ra8.views.postPanelState(panelId, state)', desc: 'Publishes JSON state to an extension panel' },
  { sig: 'ra8.commands.registerCommand(id, fn)', desc: 'Registers a command inside an extension worker' },
];
