#!/usr/bin/env bash
# Makes a clean Blade project that depends on a copy of this repository, the
# way a user's project would, and installs the package with `blade sync`:
#
#     DIR/opentelemetry   the package exactly as git would ship it
#     DIR/app          blade.toml depending on ../opentelemetry, src/main.ok = ENTRY
#
#     scripts/blade-project.sh DIR examples/quickstart.ok
#
# Needs okkama and blade (0.7.5) on PATH. Prints the project directory.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
work="${1:?project directory}"
entry="${2:?entry program, e.g. examples/quickstart.ok}"
rm -rf "$work"
mkdir -p "$work/opentelemetry" "$work/app/src"
# Tracked plus new, unignored files: what a clone of the repository holds.
(cd "$here" && git ls-files -co --exclude-standard | rsync -a --files-from=- ./ "$work/opentelemetry/")
cd "$work/app"
cat > blade.toml <<TOML
[module]
name = "app"
version = "1.0.0"

[build]
entry = "src/main.ok"
output = "target/app.spb"

[dependencies]
opentelemetry = { path = "../opentelemetry", version = "0.1.0" }
TOML
cp "$here/$entry" src/main.ok
blade sync >&2
echo "$work/app"
