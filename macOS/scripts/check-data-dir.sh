#!/bin/bash
# Run from the disposable Mac build directory. No --verify switch:
# these must fail before any window, history or volume enumeration.
set -eu
app="./FolderLens.app/Contents/MacOS/FolderLens"
check_rejected() {
    local label="$1" status=0 output
    shift
    output=$("$app" "$@" 2>&1) || status=$?
    printf '%s exit=%s %s\n' "$label" "$status" "$output"
    test "$status" = 2 && [[ "$output" == *"--data-dir"* ]]
}
check_rejected missing --data-dir
check_rejected option --data-dir --out
check_rejected file --data-dir src/Package.swift
check_rejected invalid-parent --data-dir src/Package.swift/subdirectory
