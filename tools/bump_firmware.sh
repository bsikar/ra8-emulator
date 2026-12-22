#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
#
# Bump or test the ra8-emulator commit pinned in ra8-firmware's ci/ci-config.json
# (emulator.commit); ra8-firmware no longer carries a tools/ra8_emulator submodule.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
EMU_ROOT="${EMU_ROOT:-$(cd -- "$SCRIPT_DIR/.." && pwd -P)}"
DEFAULT_FW_REPO="bsikar/ra8-firmware"

usage() {
  cat <<'USAGE'
Usage: bump_firmware.sh [options] [ref]

Bump or test ra8-firmware against a pushed ra8-emulator commit (default: HEAD).
The pin lives in ra8-firmware's ci/ci-config.json (emulator.commit).

Options:
  --dir <path>    Path to local ra8-firmware clone
                  (default: ${RA8_FIRMWARE_DIR:-<emu-root>/../ra8-firmware})
  --branch <name> Target ra8-firmware branch (default: dev)
  --test-only     Dispatch ra8-firmware workflow_dispatch with -f emulator_commit=<sha>
                  without modifying ra8-firmware git history
  --no-push       Commit the pin bump locally without pushing origin/<branch>
  --dry-run       Validate state and print planned actions without mutating anything
  --selftest      Run self-contained tests in a temporary directory
  -h, --help      Show this help text
USAGE
}

die() {
  printf 'bump_firmware: %s\n' "$*" >&2
  exit 1
}

require_arg() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
    die "$1 requires a value"
  fi
}

resolve_pushed_sha() {
  local emu_dir="$1"
  local ref="$2"
  local sha remote_branches

  git -C "$emu_dir" fetch origin --quiet
  sha="$(git -C "$emu_dir" rev-parse --verify "${ref}^{commit}" 2>/dev/null)" ||
    die "unknown commit or ref in $emu_dir: $ref"

  remote_branches="$(git -C "$emu_dir" branch -r --contains "$sha" --list 'origin/*' || true)"
  if [ -z "$remote_branches" ]; then
    die "commit $sha (${ref}) is not pushed to origin; push it first (for example: git push origin HEAD)"
  fi

  printf '%s\n' "$sha"
}

run_test_only() {
  local sha="$1"
  local branch="$2"
  local dry_run="$3"

  if [ "$dry_run" -eq 1 ]; then
    printf '[dry-run] gh workflow run -R %s ci.yml --ref %s -f emulator_commit=%s\n' \
      "$DEFAULT_FW_REPO" "$branch" "$sha"
    return 0
  fi

  command -v gh >/dev/null 2>&1 || die "gh CLI is required for --test-only"
  gh workflow run -R "$DEFAULT_FW_REPO" ci.yml --ref "$branch" -f "emulator_commit=${sha}"
  printf 'Dispatched %s ci.yml (ref=%s, emulator_commit=%s)\n' "$DEFAULT_FW_REPO" "$branch" "$sha"
}

PIN_FILE="ci/ci-config.json"

# Print the emulator commit pinned in a ci-config.json read from stdin.
read_pin() {
  sed -n '/"emulator"[[:space:]]*:/,/}/p' |
    grep -m1 -oE '"commit"[[:space:]]*:[[:space:]]*"[0-9a-f]{40}"' |
    grep -oE '[0-9a-f]{40}' || true
}

# Rewrite the emulator commit in the ci-config.json file at "$1" to "$2".
write_pin() {
  local file="$1" sha="$2" tmp
  tmp="$(mktemp)"
  sed -E "/\"emulator\"[[:space:]]*:/,/}/ s/(\"commit\"[[:space:]]*:[[:space:]]*\")[0-9a-f]{40}(\")/\1${sha}\2/" \
    "$file" >"$tmp"
  cat "$tmp" >"$file"
  rm -f "$tmp"
}

bump_pin() {
  local fw_dir="$1"
  local sha="$2"
  local branch="$3"
  local no_push="$4"
  local dry_run="$5"
  local dirty current_branch current_pin short_sha short_cur

  [ -d "$fw_dir" ] || die "ra8-firmware directory not found: $fw_dir (override with --dir or RA8_FIRMWARE_DIR)"
  git -C "$fw_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 ||
    die "not a git repository: $fw_dir"

  dirty="$(git -C "$fw_dir" status --porcelain)"
  if [ -n "$dirty" ]; then
    die "$fw_dir has a dirty working tree; commit or stash changes before bumping"
  fi

  current_branch="$(git -C "$fw_dir" symbolic-ref --short HEAD 2>/dev/null || true)"
  current_pin="$(git -C "$fw_dir" show "HEAD:$PIN_FILE" 2>/dev/null | read_pin)"
  [ -n "$current_pin" ] || die "emulator.commit not found in $PIN_FILE at HEAD in $fw_dir"

  short_sha="${sha:0:8}"
  short_cur="${current_pin:0:8}"

  if [ "$dry_run" -eq 1 ]; then
    git -C "$fw_dir" fetch origin "$branch" --quiet || true
    if [ "$current_pin" = "$sha" ]; then
      printf '[dry-run] %s emulator.commit is already pinned at %s (%s)\n' \
        "$fw_dir" "$short_sha" "$sha"
      return 0
    fi
    printf '[dry-run] would checkout %s (ff-only origin/%s) in %s\n' "$branch" "$branch" "$fw_dir"
    printf '[dry-run] would bump %s emulator.commit: %s -> %s\n' "$PIN_FILE" "$short_cur" "$short_sha"
    if [ "$no_push" -eq 0 ]; then
      printf '[dry-run] would commit "chore(emu): bump emulator pin to %s" and push origin %s\n' \
        "$short_sha" "$branch"
    else
      printf '[dry-run] would commit "chore(emu): bump emulator pin to %s" (--no-push)\n' \
        "$short_sha"
    fi
    return 0
  fi

  git -C "$fw_dir" fetch origin "$branch" --quiet
  if [ "$current_branch" != "$branch" ]; then
    git -C "$fw_dir" checkout "$branch" --quiet
  fi
  git -C "$fw_dir" merge --ff-only "origin/$branch" --quiet

  current_pin="$(read_pin <"$fw_dir/$PIN_FILE")"
  if [ "$current_pin" = "$sha" ]; then
    printf 'emulator.commit in %s (%s) is already pinned at %s\n' "$fw_dir" "$branch" "$short_sha"
    return 0
  fi

  write_pin "$fw_dir/$PIN_FILE" "$sha"
  git -C "$fw_dir" add "$PIN_FILE"
  git -C "$fw_dir" commit -m "chore(emu): bump emulator pin to ${short_sha}"

  if [ "$no_push" -eq 0 ]; then
    git -C "$fw_dir" push origin "$branch"
    printf 'Bumped emulator.commit (%s -> %s) and pushed %s to origin/%s\n' \
      "${current_pin:0:8}" "$short_sha" "$fw_dir" "$branch"
  else
    printf 'Bumped emulator.commit (%s -> %s) locally in %s (--no-push)\n' \
      "${current_pin:0:8}" "$short_sha" "$fw_dir"
  fi
}
run_selftest() {
  local tmp emu_work fw_work c1 c2 c3 got_pin

  tmp="$(mktemp -d)"
  _SELFTEST_TMP="$tmp"
  trap 'rm -rf "${_SELFTEST_TMP:-}"' RETURN

  git -c init.defaultBranch=dev init --bare --quiet "$tmp/emu.git"
  git -c init.defaultBranch=dev init --bare --quiet "$tmp/fw.git"

  git clone --quiet "$tmp/emu.git" "$tmp/emu-work"
  emu_work="$tmp/emu-work"
  git -C "$emu_work" checkout --quiet -B dev
  git -C "$emu_work" config user.name "Selftest"
  git -C "$emu_work" config user.email "selftest@example.invalid"

  echo "v1" >"$emu_work/version.txt"
  git -C "$emu_work" add version.txt
  git -C "$emu_work" commit --quiet -m "init emu v1"
  c1="$(git -C "$emu_work" rev-parse HEAD)"

  echo "v2" >"$emu_work/version.txt"
  git -C "$emu_work" add version.txt
  git -C "$emu_work" commit --quiet -m "emu v2"
  c2="$(git -C "$emu_work" rev-parse HEAD)"
  git -C "$emu_work" push --quiet origin dev

  echo "v3" >"$emu_work/version.txt"
  git -C "$emu_work" add version.txt
  git -C "$emu_work" commit --quiet -m "unpushed v3"
  c3="$(git -C "$emu_work" rev-parse HEAD)"

  git clone --quiet "$tmp/fw.git" "$tmp/fw-work"
  fw_work="$tmp/fw-work"
  git -C "$fw_work" checkout --quiet -B dev
  git -C "$fw_work" config user.name "Selftest"
  git -C "$fw_work" config user.email "selftest@example.invalid"
  mkdir -p "$fw_work/ci"
  printf '{\n  "schema_version": 1,\n  "emulator": {\n    "commit": "%s",\n    "force_recompile": false\n  }\n}\n' "$c1" >"$fw_work/$PIN_FILE"
  git -C "$fw_work" add "$PIN_FILE"
  git -C "$fw_work" commit --quiet -m "pin c1"
  git -C "$fw_work" push --quiet origin dev

  # 1. Reject unpushed commit
  if EMU_ROOT="$emu_work" bash "$SCRIPT_DIR/bump_firmware.sh" --dir "$fw_work" "$c3" >/dev/null 2>&1; then
    die "selftest failed: expected unpushed commit $c3 to be rejected"
  fi

  # 2. Dry-run leaves fw unchanged at c1
  EMU_ROOT="$emu_work" bash "$SCRIPT_DIR/bump_firmware.sh" --dir "$fw_work" --dry-run "$c2" >/dev/null
  got_pin="$(git -C "$fw_work" show "HEAD:$PIN_FILE" | read_pin)"
  [ "$got_pin" = "$c1" ] || die "selftest failed: dry-run modified pin ($got_pin != $c1)"

  # 3. Test-only dry-run succeeds without touching fw
  EMU_ROOT="$emu_work" bash "$SCRIPT_DIR/bump_firmware.sh" --test-only --dry-run "$c2" >/dev/null

  # 4. Real bump updates pin and pushes to origin dev
  EMU_ROOT="$emu_work" bash "$SCRIPT_DIR/bump_firmware.sh" --dir "$fw_work" "$c2" >/dev/null
  got_pin="$(git -C "$fw_work" show "HEAD:$PIN_FILE" | read_pin)"
  [ "$got_pin" = "$c2" ] || die "selftest failed: expected pin $c2, got $got_pin"
  got_pin="$(git -C "$tmp/fw.git" show "dev:$PIN_FILE" | read_pin)"
  [ "$got_pin" = "$c2" ] || die "selftest failed: remote dev pin mismatch ($got_pin != $c2)"

  # 5. Idempotent no-op when already pinned at c2
  EMU_ROOT="$emu_work" bash "$SCRIPT_DIR/bump_firmware.sh" --dir "$fw_work" "$c2" >/dev/null

  printf 'bump_firmware.sh --selftest: PASS (unpushed reject, dry-run, test-only, real bump+push, idempotent)\n'
}

main() {
  local fw_dir branch="dev" ref="HEAD"
  local test_only=0 no_push=0 dry_run=0 selftest=0

  if [ -n "${EMU_ROOT:-}" ]; then
    EMU_ROOT="$(cd -- "$EMU_ROOT" && pwd -P)"
  fi
  fw_dir="${RA8_FIRMWARE_DIR:-${EMU_ROOT}/../ra8-firmware}"

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dir)
        require_arg "$@"
        fw_dir="$2"
        shift 2
        ;;
      --branch)
        require_arg "$@"
        branch="$2"
        shift 2
        ;;
      --test-only)
        test_only=1
        shift
        ;;
      --no-push)
        no_push=1
        shift
        ;;
      --dry-run)
        dry_run=1
        shift
        ;;
      --selftest)
        selftest=1
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        ref="$1"
        shift
        ;;
    esac
  done

  if [ "$selftest" -eq 1 ]; then
    run_selftest
    exit 0
  fi

  local sha
  sha="$(resolve_pushed_sha "$EMU_ROOT" "$ref")"

  if [ "$test_only" -eq 1 ]; then
    run_test_only "$sha" "$branch" "$dry_run"
  else
    bump_pin "$fw_dir" "$sha" "$branch" "$no_push" "$dry_run"
  fi
}

main "$@"
