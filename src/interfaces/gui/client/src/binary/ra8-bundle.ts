/**
 * Self-contained `.ra8bundle` binary archive codec & permalink hash encoder/decoder
 * for zero-backend browser WASM sessions.
 */

const BUNDLE_MAGIC = new Uint8Array([0x52, 0x41, 0x38, 0x42]); // "RA8B"
const BUNDLE_VERSION = 1;
const FLAG_GZIP = 1 << 0;
export const PERMALINK_HASH_PREFIX = "#ra8bundle=";
export const MAX_INLINE_PERMALINK_BYTES = 196_608;

export interface Ra8BundleBinaryEntry {
  name: string;
  bytes: Uint8Array;
}

export interface Ra8BundleDocument {
  version: 1;
  name: string;
  machine: string;
  boardProfile?: string;
  elf0?: Ra8BundleBinaryEntry;
  elf1?: Ra8BundleBinaryEntry;
  sdImage?: Ra8BundleBinaryEntry;
  breakpoints?: number[];
  autoRun?: boolean;
  createdIso: string;
}

interface SerializedEntry {
  name: string;
  dataBase64: string;
}

interface SerializedBundleJson {
  format: "ra8-wasm-bundle";
  version: 1;
  name: string;
  machine: string;
  boardProfile?: string;
  elf0?: SerializedEntry;
  elf1?: SerializedEntry;
  sdImage?: SerializedEntry;
  breakpoints?: number[];
  autoRun?: boolean;
  createdIso: string;
}

export type DecodedPermalink =
  | { kind: "inline"; bundleBytes: Uint8Array }
  | { kind: "url"; url: string };

const utf8Enc = new TextEncoder();
const utf8Dec = new TextDecoder();

/** Encode bytes to standard base64 without stack overflow on large buffers. */
export function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    const slice = bytes.subarray(i, Math.min(i + chunk, bytes.length));
    let part = "";
    for (let j = 0; j < slice.length; j++) {
      part += String.fromCharCode(slice[j] ?? 0);
    }
    binary += part;
  }
  return btoa(binary);
}

/** Decode standard or URL-safe base64 to Uint8Array. */
export function base64ToBytes(b64: string): Uint8Array {
  const normalized = b64.replace(/-/g, "+").replace(/_/g, "/");
  const padLen = (4 - (normalized.length % 4)) % 4;
  const padded = normalized + "=".repeat(padLen);
  const binary = atob(padded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

/** Encode bytes to URL-safe base64 (no padding) for `#ra8bundle=...` hashes. */
export function bytesToBase64Url(bytes: Uint8Array): string {
  return bytesToBase64(bytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

async function tryGzip(raw: Uint8Array): Promise<{ bytes: Uint8Array; compressed: boolean }> {
  if (typeof CompressionStream === "undefined") {
    return { bytes: raw, compressed: false };
  }
  try {
    const copy = new Uint8Array(raw.byteLength);
    copy.set(raw);
    const stream = new Blob([copy]).stream().pipeThrough(new CompressionStream("gzip"));
    const compressed = new Uint8Array(await new Response(stream).arrayBuffer());
    return { bytes: compressed, compressed: true };
  } catch (err) {
    void err;
    return { bytes: raw, compressed: false };
  }
}

async function gunzip(gz: Uint8Array): Promise<Uint8Array> {
  if (typeof DecompressionStream === "undefined") {
    throw new Error("Gzip decompression is unavailable in this runtime");
  }
  const copy = new Uint8Array(gz.byteLength);
  copy.set(gz);
  const stream = new Blob([copy]).stream().pipeThrough(new DecompressionStream("gzip"));
  return new Uint8Array(await new Response(stream).arrayBuffer());
}

function serializeEntry(entry?: Ra8BundleBinaryEntry): SerializedEntry | undefined {
  if (!entry) return undefined;
  return { name: entry.name, dataBase64: bytesToBase64(entry.bytes) };
}

function deserializeEntry(raw: unknown): Ra8BundleBinaryEntry | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const rec = raw as Record<string, unknown>;
  if (typeof rec["name"] !== "string" || typeof rec["dataBase64"] !== "string") {
    throw new Error("Malformed binary entry in .ra8bundle");
  }
  return { name: rec["name"], bytes: base64ToBytes(rec["dataBase64"]) };
}

/** Pack a self-contained `.ra8bundle` binary (`RA8B` + version + flags + optional gzipped JSON). */
export async function encodeRa8Bundle(doc: Ra8BundleDocument): Promise<Uint8Array> {
  const payloadObj: SerializedBundleJson = {
    format: "ra8-wasm-bundle",
    version: 1,
    name: doc.name,
    machine: doc.machine || "ek-ra8d2",
    boardProfile: doc.boardProfile,
    elf0: serializeEntry(doc.elf0),
    elf1: serializeEntry(doc.elf1),
    sdImage: serializeEntry(doc.sdImage),
    breakpoints: doc.breakpoints?.map((bp) => bp >>> 0),
    autoRun: Boolean(doc.autoRun),
    createdIso: doc.createdIso || new Date().toISOString(),
  };
  const jsonBytes = utf8Enc.encode(JSON.stringify(payloadObj));
  const { bytes, compressed } = await tryGzip(jsonBytes);
  const out = new Uint8Array(6 + bytes.length);
  out.set(BUNDLE_MAGIC, 0);
  out[4] = BUNDLE_VERSION;
  out[5] = compressed ? FLAG_GZIP : 0;
  out.set(bytes, 6);
  return out;
}

/** Check whether a byte buffer starts with the `RA8B` `.ra8bundle` signature. */
export function isRa8BundleBytes(bytes: Uint8Array): boolean {
  return (
    bytes.length >= 6 &&
    bytes[0] === BUNDLE_MAGIC[0] &&
    bytes[1] === BUNDLE_MAGIC[1] &&
    bytes[2] === BUNDLE_MAGIC[2] &&
    bytes[3] === BUNDLE_MAGIC[3]
  );
}

/** Unpack and validate a `.ra8bundle` binary buffer. */
export async function decodeRa8Bundle(bytes: Uint8Array): Promise<Ra8BundleDocument> {
  if (!isRa8BundleBytes(bytes)) {
    throw new Error("Invalid .ra8bundle file: missing RA8B header");
  }
  const version = bytes[4] ?? 0;
  if (version !== BUNDLE_VERSION) {
    throw new Error(`Unsupported .ra8bundle version: ${version}`);
  }
  const flags = bytes[5] ?? 0;
  const body = bytes.subarray(6);
  const jsonBytes = (flags & FLAG_GZIP) !== 0 ? await gunzip(body) : body;
  const raw = JSON.parse(utf8Dec.decode(jsonBytes)) as Record<string, unknown>;
  if (raw["format"] !== "ra8-wasm-bundle" || raw["version"] !== 1) {
    throw new Error("Invalid .ra8bundle manifest format");
  }
  const breakpoints = Array.isArray(raw["breakpoints"])
    ? raw["breakpoints"].filter((v): v is number => typeof v === "number").map((v) => v >>> 0)
    : undefined;
  return {
    version: 1,
    name: typeof raw["name"] === "string" ? raw["name"] : "session",
    machine: typeof raw["machine"] === "string" ? raw["machine"] : "ek-ra8d2",
    boardProfile: typeof raw["boardProfile"] === "string" ? raw["boardProfile"] : undefined,
    elf0: deserializeEntry(raw["elf0"]),
    elf1: deserializeEntry(raw["elf1"]),
    sdImage: deserializeEntry(raw["sdImage"]),
    breakpoints,
    autoRun: Boolean(raw["autoRun"]),
    createdIso: typeof raw["createdIso"] === "string" ? raw["createdIso"] : new Date().toISOString(),
  };
}

/** Build a `#ra8bundle=data:...` permalink hash fragment for a packed `.ra8bundle`. */
export function encodeBundlePermalinkHash(bundleBytes: Uint8Array): string {
  if (bundleBytes.byteLength > MAX_INLINE_PERMALINK_BYTES) {
    throw new Error(
      `Bundle (${bundleBytes.byteLength} B) exceeds inline permalink limit (${MAX_INLINE_PERMALINK_BYTES} B)`
    );
  }
  return `${PERMALINK_HASH_PREFIX}data:${bytesToBase64Url(bundleBytes)}`;
}

/** Build a `#ra8bundle=url:...` permalink hash fragment referencing a hosted bundle URL. */
export function encodeUrlPermalinkHash(bundleUrl: string): string {
  return `${PERMALINK_HASH_PREFIX}url:${encodeURIComponent(bundleUrl.trim())}`;
}

/** Parse a browser location hash (`#ra8bundle=data:...` or `#ra8bundle=url:...`). */
export function parseBundlePermalinkHash(hash: string): DecodedPermalink | null {
  const trimmed = (hash || "").trim();
  if (!trimmed.startsWith(PERMALINK_HASH_PREFIX)) return null;
  const value = trimmed.slice(PERMALINK_HASH_PREFIX.length);
  if (value.startsWith("data:")) {
    const encoded = value.slice(5).trim();
    if (!encoded) return null;
    return { kind: "inline", bundleBytes: base64ToBytes(encoded) };
  }
  if (value.startsWith("url:")) {
    const url = decodeURIComponent(value.slice(4).trim());
    return url ? { kind: "url", url } : null;
  }
  return null;
}
