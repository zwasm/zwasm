#!/usr/bin/env bash
# scripts/check_debugger_identity.sh — ADR-0240 D12: a build without
# `-Ddebugger` is byte for byte the build of the tree without the debugger.
# ADR-0242 D9 asks the same of `-Dsnapshot`: IDENTITY_OPTION names the option
# (default: debugger).
#
# Builds BASE (a ref, normally the merge base) and HEAD (a ref, or the working
# tree when omitted) the same way and compares every allocated section
# (SHF_ALLOC: `.text`, `.rodata`, `.data`, `zwasm_interp`, …) of:
#   - the `zwasm` CLI, ReleaseSafe and ReleaseFast, for the host;
#   - the objects inside `libzwasm.a`, ReleaseSafe, for the host;
#   - the CLI, ReleaseSafe, cross-built for each of $IDENTITY_CROSS
#     (default: aarch64-linux-gnu x86_64-windows-gnu; set it empty to skip).
# DWARF and the symbol table are not compared: source lines move. Nor are an
# archive member's relocations; the linked CLI shows where calls resolve.
#
# Two controls run first, in the same scratch directory:
#   - A/A: BASE exported to two paths of different length builds the same
#     bytes, so a path that leaks into a section cannot pass as identity;
#   - positive: HEAD with -D$IDENTITY_OPTION=true must differ from BASE in `.text`,
#     so a comparison that sees nothing cannot pass either.
#
# Run once, in the PR that adds the option (ADR-0240 D12, ADR-0242 D9). Needs readelf
# and ar. Takes several ReleaseSafe builds: minutes.
#
# Usage:
#   bash scripts/check_debugger_identity.sh <base-ref> [<head-ref>]
set -euo pipefail
cd "$(dirname "$0")/.."

base_ref="${1:?usage: check_debugger_identity.sh <base-ref> [<head-ref>]}"
head_ref="${2:-}"
git rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null || { echo "[identity] not a commit: $base_ref" >&2; exit 2; }
cross="${IDENTITY_CROSS-aarch64-linux-gnu x86_64-windows-gnu}"
option="${IDENTITY_OPTION:-debugger}"
work="$(mktemp -d "${TMPDIR:-/tmp}/zwasm-identity.XXXXXX")"
trap 'rm -rf "$work"' EXIT

export_ref() { # <ref> <dir>
    mkdir -p "$2"
    git archive "$1" | tar -x -C "$2"
}
export_tree() { # <dir>: tracked + untracked, ignored files left out
    mkdir -p "$1"
    git ls-files -co --exclude-standard -z | tar --null -cf - -T - | tar -x -C "$1"
}

build() { # <dir> <prefix> <zig build args...>
    local dir="$1" prefix="$2"
    shift 2
    (cd "$dir" && zig build -p "$prefix" "$@" >"$prefix.log" 2>&1) || {
        echo "[identity] build failed in $dir ($*); log: $prefix.log" >&2
        tail -20 "$prefix.log" >&2
        exit 1
    }
}

# Every allocated section: name, type, address, file offset and size, in
# hex. `readelf -S -W` for ELF, whatever the target; `objdump -h` for a
# Windows exe (PE), where it prints CONTENTS or not in place of a type.
alloc_sections() {
    if readelf -h "$1" >/dev/null 2>&1; then
        readelf -S -W "$1" | awk '/^ *\[ *[0-9]+\]/ {
            sub(/^ *\[ *[0-9]+\] */, "")
            if ($7 ~ /A/) print $1, $2, $3, $4, $5
        }'
    else
        objdump -h "$1" | awk '/^ *[0-9]+ / { n = $2; size = $3; vma = $4; off = $6; getline
            if ($0 ~ /ALLOC/) print n, ($0 ~ /CONTENTS/ ? "PROGBITS" : "NOBITS"), vma, off, size }'
    fi
}

# The section's bytes on stdout; nothing for NOBITS, which has none.
section_bytes() { # <file> <type> <hex offset> <hex size>
    [ "$2" = NOBITS ] && return 0
    tail -c +$((0x$3 + 1)) "$1" | head -c $((0x$4))
}

# Compare one ELF file pair; print the first difference and return 1.
compare_elf() { # <label> <a> <b>
    local label="$1" a="$2" b="$3" la lb
    la="$(alloc_sections "$a")"
    lb="$(alloc_sections "$b")"
    if [ -z "$la" ]; then
        echo "[identity] $label: readelf listed no allocated section of $a"
        return 1
    fi
    # Name, type, address and size must match; the file offset may not.
    if [ "$(cut -d' ' -f1-3,5 <<<"$la")" != "$(cut -d' ' -f1-3,5 <<<"$lb")" ]; then
        echo "[identity] $label: section lists differ"
        diff <(cut -d' ' -f1-3,5 <<<"$la") <(cut -d' ' -f1-3,5 <<<"$lb") | head -10
        return 1
    fi
    local name type addr off size boff rc=0 n=0
    while read -r name type addr off size; do
        # A Windows exe's `.buildid` is the CodeView record naming its .pdb:
        # the .pdb's path and a GUID, debug information like DWARF.
        [ "$name" = .buildid ] && continue
        n=$((n + 1))
        boff="$(awk -v n="$name" '$1 == n { print $4; exit }' <<<"$lb")"
        if ! cmp -s <(section_bytes "$a" "$type" "$off" "$size") <(section_bytes "$b" "$type" "$boff" "$size"); then
            echo "[identity] $label: section $name differs"
            rc=1
        fi
    done <<<"$la"
    [ "$rc" = 0 ] && echo "[identity] $label: $n allocated sections identical"
    return $rc
}

# A ReleaseSafe member is named by its cache path, which differs between the
# two builds; `ar x` writes it there, so its directory has to exist. Members
# are compared in archive order, under their base names.
extract_members() { # <archive> <dir>
    local i=0 m
    mkdir -p "$2/x"
    for m in $(ar t "$1"); do mkdir -p "$2/x/$(dirname "$m")"; done
    (cd "$2/x" && ar x "$1")
    for m in $(ar t "$1"); do
        i=$((i + 1))
        mv "$2/x/$m" "$2/$i-$(basename "$m")"
    done
    rm -rf "$2/x"
}

compare_archive() { # <label> <a.a> <b.a>
    local label="$1" ma="$work/ar_a" mb="$work/ar_b" m rc=0
    rm -rf "$ma" "$mb"
    extract_members "$2" "$ma"
    extract_members "$3" "$mb"
    if [ "$(ls "$ma")" != "$(ls "$mb")" ]; then
        echo "[identity] $label: archive members differ"
        return 1
    fi
    for m in $(ls "$ma"); do
        compare_elf "$label $m" "$ma/$m" "$mb/$m" || rc=1
    done
    return $rc
}

echo "[identity] base $base_ref ($(git rev-parse --short "$base_ref")), head ${head_ref:-working tree}"
export_ref "$base_ref" "$work/base"
export_ref "$base_ref" "$work/base_at_a_longer_path"
if [ -n "$head_ref" ]; then export_ref "$head_ref" "$work/head"; else export_tree "$work/head"; fi

fail=0

# Control 1, A/A.
build "$work/base" "$work/o_base_safe" -Doptimize=ReleaseSafe
build "$work/base_at_a_longer_path" "$work/o_base2_safe" -Doptimize=ReleaseSafe
compare_elf "control A/A (base at two paths), CLI ReleaseSafe" \
    "$work/o_base_safe/bin/zwasm" "$work/o_base2_safe/bin/zwasm" || {
    echo "[identity] FAIL: the base build depends on its path; no comparison is meaningful" >&2
    exit 1
}

# Control 2, positive.
build "$work/head" "$work/o_head_on" -Doptimize=ReleaseSafe "-D$option=true"
text_of() { # <file>
    local l
    l="$(alloc_sections "$1" | awk '$1 == ".text"')"
    # shellcheck disable=SC2086
    section_bytes "$1" $(cut -d' ' -f2,4,5 <<<"$l")
}
if cmp -s <(text_of "$work/o_base_safe/bin/zwasm") <(text_of "$work/o_head_on/bin/zwasm"); then
    echo "[identity] FAIL: control: -D$option=true builds the same .text as base" >&2
    exit 1
fi
echo "[identity] control positive: -D$option=true differs from base in .text"

# The comparisons.
build "$work/head" "$work/o_head_safe" -Doptimize=ReleaseSafe
compare_elf "CLI ReleaseSafe" "$work/o_base_safe/bin/zwasm" "$work/o_head_safe/bin/zwasm" || fail=1

build "$work/base" "$work/o_base_fast" -Doptimize=ReleaseFast
build "$work/head" "$work/o_head_fast" -Doptimize=ReleaseFast
compare_elf "CLI ReleaseFast" "$work/o_base_fast/bin/zwasm" "$work/o_head_fast/bin/zwasm" || fail=1

build "$work/base" "$work/o_base_lib" static-lib -Doptimize=ReleaseSafe
build "$work/head" "$work/o_head_lib" static-lib -Doptimize=ReleaseSafe
compare_archive "libzwasm.a ReleaseSafe" "$work/o_base_lib/lib/libzwasm.a" "$work/o_head_lib/lib/libzwasm.a" || fail=1

for t in $cross; do
    build "$work/base" "$work/o_base_$t" -Doptimize=ReleaseSafe "-Dtarget=$t"
    build "$work/head" "$work/o_head_$t" -Doptimize=ReleaseSafe "-Dtarget=$t"
    exe=zwasm
    [ -f "$work/o_base_$t/bin/zwasm.exe" ] && exe=zwasm.exe
    compare_elf "CLI ReleaseSafe $t" "$work/o_base_$t/bin/$exe" "$work/o_head_$t/bin/$exe" || fail=1
done

if [ "$fail" = 0 ]; then
    echo "[identity] OK: the default build is identical to $base_ref"
else
    echo "[identity] FAIL: the default build differs from $base_ref" >&2
    exit 1
fi
