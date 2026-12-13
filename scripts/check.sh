#!/usr/bin/env bash
# Everything but the live Collector and Jaeger run (scripts/live-test.sh):
#
#  1. okkama fmt --check, okkama check and okkama lint on every source;
#  2. the unit tests: `okkama run -t` on the package's modules (their test
#     blocks and doc examples) and on every tests/*.ok suite (these serve a
#     stub collector and two services on loopback);
#  3. the README's quickstart is examples/quickstart.ok, byte for byte;
#  4. clean external Blade projects with a copy of this repository as their
#     dependency: blade sync and blade build of the quickstart and of both
#     services of the cross-service example, each linted. The quickstart
#     needs a collector to run; scripts/live-test.sh runs it with `blade run`.
#
# Needs okkama and blade (0.7.5) on PATH, rsync and python3.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
status=0
step() { echo "== $*"; }

step "format"
okkama fmt --check src/*.ok tests/*.ok examples/*.ok || status=1

step "check and lint (package and suites)"
for f in src/*.ok tests/*.ok; do
    okkama check "$f" || status=1
    okkama lint "$f" || status=1
done

step "unit tests"
for f in src/*.ok tests/*.ok; do
    echo "-- okkama run -t $f"
    okkama run -t "$f" || status=1
done

step "README quickstart is examples/quickstart.ok"
python3 -I - "$here" <<'PY' || status=1
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])
readme = (root / "README.md").read_text(encoding="utf-8")
m = re.search(r"<!-- quickstart:begin -->\n```typescript\n(.*?)```\n<!-- quickstart:end -->", readme, re.S)
if not m:
    sys.exit("README.md has no quickstart block between the markers")
if m.group(1) != (root / "examples/quickstart.ok").read_text(encoding="utf-8"):
    sys.exit("README.md quickstart differs from examples/quickstart.ok")
print("README quickstart matches examples/quickstart.ok")
PY

for example in quickstart backend frontend; do
    step "clean Blade project: examples/$example.ok (sync, lint, build)"
    app="$("$here/scripts/blade-project.sh" "$here/.test/$example" "examples/$example.ok")"
    (cd "$app" && okkama lint src/main.ok && blade build) || status=1
done

[[ $status == 0 ]] && echo "all checks passed" || echo "CHECKS FAILED" >&2
exit $status
