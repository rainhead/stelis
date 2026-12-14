#!/usr/bin/env bash
# Run one command with the collection `stelis` linked to THIS checkout's src/ (st-eaf).
#
#   scripts/with-this-engine.sh racket src/main.rkt --project ~/dev/salishsea-io/stelis/salishsea.rkt fetch
#
# A project module kept outside this repository requires the engine as `stelis/model`
# and the rest, and those load from whichever checkout the standing link names
# (scripts/link-collection.sh). When that is another checkout, src/main.rkt from this
# one meets a project value made by the other engine, and refuses it as "not a project
# value". This links this checkout for the one command only: PLTADDONDIR points at a
# fresh directory, where a user-scope link to src/ wins over an installation-wide link
# elsewhere. The standing link, which the nightly may need, is left alone.
#
# The fresh add-on directory hides every user-scope package, so the sha package the
# engine needs is linked there too, from wherever it loads now. The directory is
# removed when the command ends, and the command's exit code is this script's.
set -euo pipefail
if [[ $# -eq 0 ]]; then
    echo "usage: with-this-engine.sh <command> [args...]" >&2
    exit 2
fi
src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../src" && pwd -P)"
# found before PLTADDONDIR changes, so a user-scope install is still visible
if ! sha="$(racket -l racket/base -l racket/path \
                -e '(display (path-only (collection-file-path "main.rkt" "sha")))' 2> /dev/null)"; then
    echo "with-this-engine: the sha package does not load; install it first (see racket-deps.txt)" >&2
    exit 1
fi
addon="$(mktemp -d "${TMPDIR:-/tmp}/stelis-addon-XXXXXX")"
trap 'rm -rf "$addon"' EXIT
export PLTADDONDIR="$addon"
racket -l- raco link --name stelis "$src"
racket -l- raco link --name sha "$sha"
"$@"
