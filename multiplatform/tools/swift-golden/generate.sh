#!/usr/bin/env bash
# Regenerate the cross-implementation golden vectors from the Swift app.
#
# The TypeScript port and the Swift app must agree byte-for-byte about derived keys,
# ciphertexts and facelet strings, or the two builds cannot talk to the same cube and cannot
# read each other's backups. This script runs the SWIFT implementation and prints the values
# the vitest golden suites assert against.
#
# Swift's multi-file script mode silently no-ops, so the sources are concatenated into one
# file before running — see CLAUDE.md.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="${1:-$HERE/../../../BLDTrainer}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

# --- cube model -------------------------------------------------------------
cat "$SRC/Models/CubeState.swift" "$SRC/Models/CubeOrientation.swift" > "$OUT/cube.swift"
sed -n '/^\/\/ ---- golden vector harness ----$/,$p' "$HERE/_generated_cube.swift" >> "$OUT/cube.swift"
swift "$OUT/cube.swift"

# --- crypto -----------------------------------------------------------------
cat "$SRC/Services/AESHelper.swift" > "$OUT/aes.swift"
sed -n '/^func hx(/,$p' "$HERE/_generated_aes.swift" >> "$OUT/aes.swift"
swift "$OUT/aes.swift"

# --- BLD case generators ----------------------------------------------------
cat "$SRC/Models/CubeState.swift" "$SRC/Models/CubeOrientation.swift" \
    "$SRC/Models/BLDData.swift" "$SRC/Models/BLDPairGenerator.swift" > "$OUT/bld.swift"
sed -n '/^\/\/ ---- stubs ----$/,$p' "$HERE/_generated_bld.swift" >> "$OUT/bld.swift"
swift "$OUT/bld.swift"

# --- stats density / progression math ---------------------------------------
# Unlike the sections above, the source here is a SwiftUI View: the math is private statics on
# `SolveStatDensityView` and cannot be imported. Slice the two pure regions out of the real
# file, unprivate them, and wrap them in an enum the harness can call — so the vectors still
# come from the shipping source rather than from a transcription of it.
DENSITY_SRC="$SRC/Views/SolveStatDensityView.swift"
unprivate() { sed -e 's/private static func/static func/' -e 's/private struct/struct/'; }

sed -n '/^\/\/ ---- stubs ----$/,/^\/\/ ---- extracted ----$/p' \
    "$HERE/_generated_density.swift" > "$OUT/density.swift"
# Region A: the progression chart's AreaPoint + run flattening.
sed -n '/\/\/\/ One vertex of the colored under-area/,/@ChartContentBuilder/p' \
    "$DENSITY_SRC" | sed '$d' | unprivate >> "$OUT/density.swift"
# Region B: beatsFraction through the KDE, area splitting, stride and label helpers.
sed -n '/\/\/\/ Continuous empirical "beats" fraction/,/\/\/\/ Tiny horizontal dashed-line swatch/p' \
    "$DENSITY_SRC" | sed '$d' | unprivate >> "$OUT/density.swift"
echo '}' >> "$OUT/density.swift"
sed -n '/^\/\/ ---- main ----$/,$p' "$HERE/_generated_density.swift" >> "$OUT/density.swift"
swift "$OUT/density.swift"
