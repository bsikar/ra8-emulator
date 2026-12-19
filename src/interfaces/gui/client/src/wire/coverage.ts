/**
 * Code coverage RPC codecs and typed JSON snapshot parser matching
 * `src/interfaces/rpc/session/coverage_handlers.zig` and `json_report.zig`.
 */

import { decodeTextSlice, encodeCoreOnly } from "../transport/envelope.js";
import { Core } from "./types.js";

export interface CoverageSummary {
  files: number;
  functions_found: number;
  functions_hit: number;
  function_pct: number;
  lines_found: number;
  lines_hit: number;
  line_pct: number;
  branches_found: number;
  branches_hit: number;
  branch_pct: number;
  mcdc_decisions_total: number;
  mcdc_decisions_covered: number;
  mcdc_conditions_total: number;
  mcdc_conditions_covered: number;
  mcdc_pct: number;
  unmapped_blocks: number;
  unmapped_branches: number;
}

export interface CoverageFunctionEntry {
  name: string;
  start_line: number;
  start_pc: number;
  hits: number;
}

export interface CoverageLineEntry {
  line: number;
  hits: number;
}

export interface CoverageBranchEntry {
  line: number;
  pc: number;
  block_id: number;
  taken: number;
  not_taken: number;
}

export interface CoverageFileEntry {
  path: string;
  functions_found: number;
  functions_hit: number;
  lines_found: number;
  lines_hit: number;
  branches_found: number;
  branches_hit: number;
  functions: CoverageFunctionEntry[];
  lines: CoverageLineEntry[];
  branches: CoverageBranchEntry[];
}

export interface CoverageSnapshot {
  schema_version: number;
  summary: CoverageSummary;
  files: CoverageFileEntry[];
}

function asRecord(val: unknown, label: string): Record<string, unknown> {
  if (!val || typeof val !== "object" || Array.isArray(val)) {
    throw new Error(`Invalid CoverageSnapshot: expected object for ${label}`);
  }
  return val as Record<string, unknown>;
}

function asNum(val: unknown, fallback = 0): number {
  return typeof val === "number" && Number.isFinite(val) ? val : fallback;
}

function asStr(val: unknown, fallback = ""): string {
  return typeof val === "string" ? val : fallback;
}

function parseSummary(raw: unknown): CoverageSummary {
  const s = asRecord(raw, "summary");
  return {
    files: asNum(s["files"]),
    functions_found: asNum(s["functions_found"]),
    functions_hit: asNum(s["functions_hit"]),
    function_pct: asNum(s["function_pct"]),
    lines_found: asNum(s["lines_found"]),
    lines_hit: asNum(s["lines_hit"]),
    line_pct: asNum(s["line_pct"]),
    branches_found: asNum(s["branches_found"]),
    branches_hit: asNum(s["branches_hit"]),
    branch_pct: asNum(s["branch_pct"]),
    mcdc_decisions_total: asNum(s["mcdc_decisions_total"]),
    mcdc_decisions_covered: asNum(s["mcdc_decisions_covered"]),
    mcdc_conditions_total: asNum(s["mcdc_conditions_total"]),
    mcdc_conditions_covered: asNum(s["mcdc_conditions_covered"]),
    mcdc_pct: asNum(s["mcdc_pct"]),
    unmapped_blocks: asNum(s["unmapped_blocks"]),
    unmapped_branches: asNum(s["unmapped_branches"]),
  };
}

function parseFileEntry(raw: unknown): CoverageFileEntry {
  const f = asRecord(raw, "file");
  const rawFns = Array.isArray(f["functions"]) ? f["functions"] : [];
  const rawLines = Array.isArray(f["lines"]) ? f["lines"] : [];
  const rawBranches = Array.isArray(f["branches"]) ? f["branches"] : [];

  return {
    path: asStr(f["path"]),
    functions_found: asNum(f["functions_found"]),
    functions_hit: asNum(f["functions_hit"]),
    lines_found: asNum(f["lines_found"]),
    lines_hit: asNum(f["lines_hit"]),
    branches_found: asNum(f["branches_found"]),
    branches_hit: asNum(f["branches_hit"]),
    functions: rawFns.map((item) => {
      const r = asRecord(item, "function");
      return {
        name: asStr(r["name"]),
        start_line: asNum(r["start_line"]),
        start_pc: asNum(r["start_pc"]),
        hits: asNum(r["hits"]),
      };
    }),
    lines: rawLines.map((item) => {
      const r = asRecord(item, "line");
      return {
        line: asNum(r["line"]),
        hits: asNum(r["hits"]),
      };
    }),
    branches: rawBranches.map((item) => {
      const r = asRecord(item, "branch");
      return {
        line: asNum(r["line"]),
        pc: asNum(r["pc"]),
        block_id: asNum(r["block_id"]),
        taken: asNum(r["taken"]),
        not_taken: asNum(r["not_taken"]),
      };
    }),
  };
}

export function encodeCoverageRequest(core: Core): Uint8Array {
  return encodeCoreOnly(core);
}

export function parseCoverageSnapshot(json: string): CoverageSnapshot {
  let parsed: unknown;
  try {
    parsed = JSON.parse(json);
  } catch (err) {
    throw new Error(`Invalid CoverageSnapshot JSON: ${err instanceof Error ? err.message : String(err)}`);
  }
  const root = asRecord(parsed, "root");
  const schemaVersion = asNum(root["schema_version"], -1);
  if (schemaVersion !== 1) {
    throw new Error(`Unsupported CoverageSnapshot schema_version: ${String(root["schema_version"])}`);
  }
  const rawFiles = Array.isArray(root["files"]) ? root["files"] : [];
  return {
    schema_version: schemaVersion,
    summary: parseSummary(root["summary"]),
    files: rawFiles.map(parseFileEntry),
  };
}

export function decodeCoverageSnapshotPayload(data: Uint8Array): {
  json: string;
  snapshot: CoverageSnapshot;
} {
  const json = decodeTextSlice(data);
  return { json, snapshot: parseCoverageSnapshot(json) };
}
