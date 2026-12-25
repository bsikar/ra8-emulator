#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
#
# Bump or test the ra8-emulator dependency pinned in sibling ra8-firmware
# (RA8CI-377 / RFC 0002 section 1.4):
# - Replaces sed edits with `ra8_ci_tools zon-pin` targeting
#   `tools/eil_harness/build.zig.zon` in the modular `build/` tree.
# - `--test-only <ref>` computes the cryptographic Zig 0.17.0 package hash
#   locally via `zig fetch` and dispatches `bsikar/ra8-firmware` `ci.yml`
#   with SHA + hash + optimize mode.

set -euo pipefail

FW_REPO="${RA8_FIRMWARE_REPO:-bsikar/ra8-firmware}"
EMU_REPO="${RA8_EMULATOR_REPO:-bsikar/ra8-emulator}"
FW_REF="${RA8_FIRMWARE_REF:-dev}"
FW_CHECKOUT="${RA8_FIRMWARE_CHECKOUT:-${RA8_FIRMWARE_DIR:-../ra8-firmware}}"
TEST_ONLY=0
DRY_RUN=0
EMU_OPTIMIZE="ReleaseSafe"
FW_RPC_REF=""
TARGET_MODEL_REF=""
EMU_REF=""

usage() {
  cat <<'EOF'
Usage:
  bump_firmware.sh [--test-only] [--dry-run] [--dir PATH] [--branch REF]
                   [--emu-optimize ReleaseSafe|ReleaseFast]
                   [--fw-rpc REF] [--target-model REF] [emulator-ref]

Options:
  --test-only             Dispatch bsikar/ra8-firmware ci.yml with verified Zig
                          package hash(es) without mutating ra8-firmware
  --dry-run               Resolve SHAs/hashes and print planned action only
  --dir PATH              Path to sibling ra8-firmware checkout
                          (default: $RA8_FIRMWARE_CHECKOUT, $RA8_FIRMWARE_DIR,
                          or ../ra8-firmware)
  --branch REF            Target ra8-firmware ref for --test-only (default: dev)
  --emu-optimize MODE     ReleaseSafe (default) or ReleaseFast
  --fw-rpc REF            Optional bsikar/fw-rpc ref to test or pin
  --target-model REF      Optional bsikar/ra8-target-model ref to test or pin
  -h, --help              Show this help text
EOF
}

die() {
  printf 'bump_firmware: %s\n' "$*" >&2
  exit 1
}

require_arg() {
  if [[ "$#" -lt 2 ]] || [[ -z "${2:-}" ]]; then
    die "$1 requires a value"
  fi
}

resolve_github_sha() {
  local repo="$1"
  local ref="$2"
  gh api "repos/${repo}/commits/${ref}" --jq '.sha'
}

compute_zig_hash() {
  local repo="$1"
  local sha="$2"
  local tmp_cache
  tmp_cache="$(mktemp -d)"
  trap 'rm -rf -- "${tmp_cache:-}"' RETURN
  ZIG_GLOBAL_CACHE_DIR="${tmp_cache}" \
    zig fetch "https://github.com/${repo}/archive/${sha}.tar.gz"
}

resolve_ci_tools() {
  local fw_dir="$1"
  if command -v ra8_ci_tools >/dev/null 2>&1; then
    command -v ra8_ci_tools
    return 0
  fi
  if [[ -x "${fw_dir}/scripts/ci/ra8_ci_tools.sh" ]]; then
    printf '%s\n' "${fw_dir}/scripts/ci/ra8_ci_tools.sh"
    return 0
  fi
  die "ra8_ci_tools not found in PATH or ${fw_dir}/scripts/ci/ra8_ci_tools.sh"
}

zon_pin_dep() {
  local ci_tools="$1"
  local dep="$2"
  local repo="$3"
  local sha="$4"
  local hash="$5"
  local url="https://github.com/${repo}/archive/${sha}.tar.gz"

  if [[ "${DRY_RUN}" -eq 1 ]]; then
    printf '[dry-run] %s zon-pin --zon tools/eil_harness/build.zig.zon --dep %s --url %s --hash %s\n' \
      "${ci_tools}" "${dep}" "${url}" "${hash}"
    return 0
  fi

  (
    cd "${FW_CHECKOUT}"
    "${ci_tools}" zon-pin \
      --zon tools/eil_harness/build.zig.zon \
      --dep "${dep}" \
      --url "${url}" \
      --hash "${hash}"
  )
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --test-only)
      TEST_ONLY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --dir)
      require_arg "$@"
      FW_CHECKOUT="$2"
      shift 2
      ;;
    --branch)
      require_arg "$@"
      FW_REF="$2"
      shift 2
      ;;
    --emu-optimize)
      require_arg "$@"
      EMU_OPTIMIZE="$2"
      shift 2
      ;;
    --fw-rpc)
      require_arg "$@"
      FW_RPC_REF="$2"
      shift 2
      ;;
    --target-model)
      require_arg "$@"
      TARGET_MODEL_REF="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      printf 'unknown flag: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      EMU_REF="$1"
      shift
      ;;
  esac
done

case "${EMU_OPTIMIZE}" in
  ReleaseSafe | ReleaseFast) ;;
  *)
    die "unsupported --emu-optimize value: ${EMU_OPTIMIZE} (expected ReleaseSafe or ReleaseFast)"
    ;;
esac

if [[ -z "${EMU_REF}" ]]; then
  EMU_REF="$(git rev-parse HEAD)"
fi

EMU_SHA="$(resolve_github_sha "${EMU_REPO}" "${EMU_REF}")"
EMU_HASH="$(compute_zig_hash "${EMU_REPO}" "${EMU_SHA}")"
printf 'Resolved %s@%s -> %s\n' "${EMU_REPO}" "${EMU_SHA}" "${EMU_HASH}" >&2

RPC_SHA=""
RPC_HASH=""
if [[ -n "${FW_RPC_REF}" ]]; then
  RPC_SHA="$(resolve_github_sha "bsikar/fw-rpc" "${FW_RPC_REF}")"
  RPC_HASH="$(compute_zig_hash "bsikar/fw-rpc" "${RPC_SHA}")"
  printf 'Resolved bsikar/fw-rpc@%s -> %s\n' "${RPC_SHA}" "${RPC_HASH}" >&2
fi

TM_SHA=""
TM_HASH=""
if [[ -n "${TARGET_MODEL_REF}" ]]; then
  TM_SHA="$(resolve_github_sha "bsikar/ra8-target-model" "${TARGET_MODEL_REF}")"
  TM_HASH="$(compute_zig_hash "bsikar/ra8-target-model" "${TM_SHA}")"
  printf 'Resolved bsikar/ra8-target-model@%s -> %s\n' "${TM_SHA}" "${TM_HASH}" >&2
fi

if [[ "${TEST_ONLY}" -eq 1 ]]; then
  dispatch_args=(
    workflow run -R "${FW_REPO}" ci.yml --ref "${FW_REF}"
    -f "emulator_commit=${EMU_SHA}"
    -f "emulator_zig_hash=${EMU_HASH}"
    -f "emu_optimize=${EMU_OPTIMIZE}"
  )
  if [[ -n "${RPC_SHA}" ]]; then
    dispatch_args+=(-f "fw_rpc_commit=${RPC_SHA}" -f "fw_rpc_zig_hash=${RPC_HASH}")
  fi
  if [[ -n "${TM_SHA}" ]]; then
    dispatch_args+=(-f "target_model_commit=${TM_SHA}" -f "target_model_zig_hash=${TM_HASH}")
  fi
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    printf '[dry-run] gh'
    printf ' %q' "${dispatch_args[@]}"
    printf '\n'
    exit 0
  fi
  gh "${dispatch_args[@]}"
  printf 'Dispatched --test-only EIL run on %s@%s (%s)\n' \
    "${FW_REPO}" "${FW_REF}" "${EMU_OPTIMIZE}"
  exit 0
fi

# Real pin bump: rewrite tools/eil_harness/build.zig.zon via ra8_ci_tools zon-pin
# (no sed; expects modular ra8-firmware build/ + tools/eil_harness/build.zig.zon).
if [[ ! -d "${FW_CHECKOUT}/build" ]]; then
  die "${FW_CHECKOUT}/build not found (expected modular ra8-firmware checkout)"
fi
if [[ ! -f "${FW_CHECKOUT}/tools/eil_harness/build.zig.zon" ]]; then
  die "${FW_CHECKOUT}/tools/eil_harness/build.zig.zon not found"
fi

CI_TOOLS="$(resolve_ci_tools "${FW_CHECKOUT}")"
zon_pin_dep "${CI_TOOLS}" "ra8_emulator" "${EMU_REPO}" "${EMU_SHA}" "${EMU_HASH}"
if [[ -n "${RPC_SHA}" ]]; then
  zon_pin_dep "${CI_TOOLS}" "fw_rpc" "bsikar/fw-rpc" "${RPC_SHA}" "${RPC_HASH}"
fi
if [[ -n "${TM_SHA}" ]]; then
  zon_pin_dep "${CI_TOOLS}" "ra8_target_model" "bsikar/ra8-target-model" "${TM_SHA}" "${TM_HASH}"
fi
if [[ "${DRY_RUN}" -eq 0 ]]; then
  printf 'Updated %s/tools/eil_harness/build.zig.zon -> %s (%s)\n' \
    "${FW_CHECKOUT}" "${EMU_SHA}" "${EMU_HASH}"
fi
