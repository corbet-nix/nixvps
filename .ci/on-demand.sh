#!/usr/bin/env bash
set -euo pipefail
trap 'bash .ci/not-run.sh' EXIT
# The tests on demand are not built here, but each still has to evaluate. One nix process each: all in one take too much memory.
names=$(nix eval --no-update-lock-file --raw .#lib.checkSets.on-demand --apply toString)
broken=
for name in $names; do
  echo "evaluating $name (not built)"
  nix eval --no-update-lock-file --raw ".#$name.drvPath" || broken+=" $name"
  echo
done
[ -z "$broken" ] || { echo "tests on demand that no longer evaluate:$broken" >&2; exit 1; }
