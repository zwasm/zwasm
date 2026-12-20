#!/usr/bin/env bash
# scripts/check_debugger_absent.sh — ADR-0240 D12: a build without `-Ddebugger`
# carries none of the debugger's code. Lists the default `zwasm` CLI with `nm`
# and fails on any function of `runtime/debug.zig` or the hooked interpreter
# loop. Positive control: the same listing of a `-Ddebugger=true` CLI build
# must find them, so a pattern that no longer matches what the compiler names,
# or an empty listing, cannot pass.
#
# Linux only (ADR-0240 D12): a Windows exe keeps its symbols in the .pdb, so
# `nm` lists none, and the fences are comptime and the same for every target.
#
# Usage: bash scripts/check_debugger_absent.sh
set -euo pipefail
cd "$(dirname "$0")/.."

# What the debugger adds and nothing else names: the module's functions and
# the generic dispatch loop's hooked copy. Functions only (`t`/`T`): a Debug
# build lists the constants `runtime.debug.enabled` and `runtime.debug.off`
# in either build.
pattern='runtime\.debug\.|RunFrame\(true\)|interp\.dispatch\.runHooked'

if [ "$(uname -s)" != "Linux" ]; then
    echo "[debugger-absent] skipped: the row runs on the Linux legs (ADR-0240 D12)"
    exit 0
fi

out="$(mktemp -d "${TMPDIR:-/tmp}/zwasm-dbg-absent.XXXXXX")"
trap 'rm -rf "$out"' EXIT

list() { # <prefix> <zig build args...>; prints the CLI's symbols to <prefix>.syms
    local prefix="$1"
    shift
    zig build -p "$prefix" "$@"
    local bin="$prefix/bin/zwasm"
    nm "$bin" 2>/dev/null | awk '$2 ~ /^[tT]$/ { print $3 }' > "$prefix.syms" || :
    if [ ! -s "$prefix.syms" ]; then
        echo "[debugger-absent] FAIL: nm listed no symbols of $bin" >&2
        exit 1
    fi
}

list "$out/off"
if grep -qE "$pattern" "$out/off.syms"; then
    echo "[debugger-absent] FAIL: the default build carries debugger symbols:" >&2
    grep -E "$pattern" "$out/off.syms" | head -5 >&2
    exit 1
fi
echo "[debugger-absent] default build: no debugger function among $(wc -l < "$out/off.syms") listed"

list "$out/on" -Ddebugger=true
n="$(grep -cE "$pattern" "$out/on.syms" || :)"
if [ "$n" -eq 0 ]; then
    echo "[debugger-absent] FAIL: control: -Ddebugger=true lists no debugger function; the pattern sees nothing" >&2
    exit 1
fi
echo "[debugger-absent] control: -Ddebugger=true lists $n debugger functions"
