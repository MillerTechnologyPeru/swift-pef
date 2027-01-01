#!/bin/sh
# Reports what the corpus still needs, and with --run runs each program past the calls it lacks.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
fixtures=${PEF_FIXTURES_DIR:-$root/.build/fixtures}
bluebox=${BLUEBOX:-$root/.build/debug/bluebox}
out=${CORPUS_OUT:-$root/.build/corpus}
seconds=${CORPUS_SECONDS:-60}

[ -d "$fixtures" ] || { echo "no corpus at $fixtures (set PEF_FIXTURES_DIR)" >&2; exit 2; }
mkdir -p "$out"
$bluebox --report-imports "$fixtures" | tee "$out/imports.txt"
[ "${1:-}" = "--run" ] || exit 0

grep -E '^/.*: [0-9]+ imports, ' "$out/imports.txt" | sed -E 's/: [0-9]+ imports, .*//' | while IFS= read -r program; do
    name=$(basename "$program" | tr -c 'A-Za-z0-9._-\n' '_')
    echo "== $program"
    # A program that reaches its event loop never returns.
    timeout "$seconds" $bluebox --keep-going --mount-folder --framebuffer "$out/$name.ppm" "$program" \
        > "$out/$name.log" 2>&1 || true
    grep -c '^bluebox: unserved ' "$out/$name.log" | sed 's/^/   unserved calls made: /'
    tail -n 3 "$out/$name.log" | sed 's/^/   /'
done
