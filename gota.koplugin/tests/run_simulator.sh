#!/usr/bin/env bash
# Usage: bash tests/run_simulator.sh /path/to/isolated/koreader-runtime
# Requires the SDL runtime, its own LuaJIT, Python 3 and Gota linked in plugins.
set -euo pipefail
plugin="$(cd "$(dirname "$0")/.." && pwd -P)"
runtime="$(cd "${1:?Pass the path of an isolated KOReader SDL runtime}" && pwd -P)"
if [[ ! -x "$runtime/luajit" || ! -f "$runtime/reader.lua" || ! "$runtime/plugins/gota.koplugin" -ef "$plugin" ]]; then
    echo "Expected a KOReader emulator runtime linked to this Gota checkout." >&2
    exit 1
fi
results="$(mktemp -d "${TMPDIR:-/tmp}/gota-simulator.XXXXXX")"
echo "RESULTS_DIR=$results"
cd "$runtime"
mkdir "$results/outside"

run_widgets() {
    local profile="$1"
    KO_HOME="$(mktemp -d "$results/gota-ui-qa.XXXXXX")"
    export KO_HOME EMULATE_READER_W="$(($2 / scale))" EMULATE_READER_H="$(($3 / scale))" EMULATE_READER_DPI="$4"
    export GOTA_QA_SIZE="${2}x${3}"
    ln -s "$results/outside" "$KO_HOME/gota_articles"
    echo "$profile: $KO_HOME"
    ./luajit "$plugin/tests/runtime_ui.lua" > "$KO_HOME/test.log" 2>&1 || {
        tail -25 "$KO_HOME/test.log"
        return 1
    }
    grep -E '^(PASS|SIZE|FRAME)' "$KO_HOME/test.log"
}

# The macOS Retina SDL build scales the requested window by two.
scale="${GOTA_SDL_SCALE:-2}"
[[ "$scale" == 1 || "$scale" == 2 ]] || { echo "GOTA_SDL_SCALE must be 1 or 2"; exit 1; }
run_widgets portrait 600 800 167
run_widgets landscape 800 600 167
run_widgets legacy 758 1024 212
run_widgets paperwhite 1072 1448 300

for test in gettext operations; do
    KO_HOME="$(mktemp -d "$results/gota-qa.XXXXXX")"
    ./luajit "$plugin/tests/runtime_$test.lua" > "$results/$test.log" 2>&1 || {
        tail -25 "$results/$test.log"
        exit 1
    }
    grep '^PASS' "$results/$test.log"
done

# A late user patch is only loaded in this disposable profile.
KO_HOME="$(mktemp -d "$results/gota-reader-qa.XXXXXX")"
export GOTA_QA_HOME="$KO_HOME" EMULATE_READER_W="$((600 / scale))" EMULATE_READER_H="$((800 / scale))" EMULATE_READER_DPI=167
echo "reader: $KO_HOME"
mkdir "$KO_HOME/patches"
ln -s "$plugin/tests/runtime_reader.lua" "$KO_HOME/patches/2-gota-qa.lua"
printf '%s\n' 'return {debug=true,language="es",emulator_fake_wifi_connected=false}' > "$KO_HOME/settings.reader.lua"
python3 -c 'import os, subprocess, sys
sys.exit(subprocess.run(["./luajit", "reader.lua", "-d", os.environ["KO_HOME"]], timeout=45).returncode)' \
    > "$KO_HOME/reader.log" 2>&1 || { tail -25 "$KO_HOME/reader.log"; exit 1; }
grep -E 'Gota HTML|full-reader styles|PASS Gota ReaderUI' "$KO_HOME/reader.log"
grep -q 'PASS Gota ReaderUI' "$KO_HOME/reader.log"
