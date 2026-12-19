import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const guiRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const repoRoot = path.resolve(guiRoot, '..', '..', '..');
const envPath = process.env['RA8_WASM_PATH'];
const srcWasm = envPath
  ? path.resolve(envPath)
  : path.join(repoRoot, 'zig-out', 'bin', 'ra8_emulator.wasm');
const dstDir = path.join(guiRoot, 'public', 'wasm');
const dstWasm = path.join(dstDir, 'ra8_emulator.wasm');
const buildIfMissing = process.argv.includes('--build-if-missing');

if (!fs.existsSync(srcWasm) && buildIfMissing && !envPath) {
  console.log('sync-wasm: ra8_emulator.wasm missing; building via zig build wasm -Doptimize=ReleaseSmall -j2');
  execFileSync('zig', ['build', 'wasm', '-Doptimize=ReleaseSmall', '-j2'], {
    cwd: repoRoot,
    stdio: 'inherit',
  });
}

if (!fs.existsSync(srcWasm)) {
  console.log(`sync-wasm: ${srcWasm} not found; skipping copy (build with "zig build wasm -Doptimize=ReleaseSmall")`);
  process.exit(0);
}

fs.mkdirSync(dstDir, { recursive: true });
const srcStat = fs.statSync(srcWasm);
const dstExists = fs.existsSync(dstWasm);
const dstStat = dstExists ? fs.statSync(dstWasm) : null;
if (!dstStat || dstStat.size !== srcStat.size || dstStat.mtimeMs < srcStat.mtimeMs) {
  fs.copyFileSync(srcWasm, dstWasm);
  console.log(`sync-wasm: copied ${srcWasm} -> ${dstWasm} (${srcStat.size} bytes)`);
}
