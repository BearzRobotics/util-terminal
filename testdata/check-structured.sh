#!/bin/sh
# Checks the dksh description files in data/structured.
# Each one must have an "identify" list (strings only this program prints in --help), the list must match
# this program's own --help, and it must not also match a same-named program elsewhere in PATH.
# Usage: testdata/check-structured.sh [BIN_DIR]   (default: zig-out/bin)
cd "$(dirname "$0")/.." || exit 1
bin=$(cd "${1:-zig-out/bin}" && pwd) || exit 1
fail=0
for f in data/structured/*.json; do
  cmd=$(basename "$f" .json)
  python3 -I - "$f" <<'PY' > "${TMPDIR:-/tmp}/ident.$$" || { echo "FAIL $cmd: no identify list"; fail=1; continue; }
import json, sys
d = json.load(open(sys.argv[1]))
ids = d.get("identify")
if not isinstance(ids, list) or not ids or not all(isinstance(s, str) and s for s in ids):
    sys.exit(1)
print("\n".join(ids))
PY
  own=$("$bin/$cmd" --help 2>&1)
  matches() { # help text; true when every identify string is in it
    while IFS= read -r s; do
      printf '%s\n' "$1" | grep -qF -e "$s" || return 1
    done < "${TMPDIR:-/tmp}/ident.$$"
    return 0
  }
  matches "$own" || { echo "FAIL $cmd: identify does not match its own --help"; fail=1; }
  # every same-named program in PATH other than ours
  oldifs=$IFS; IFS=:
  for dir in $PATH; do
    [ -n "$dir" ] && [ -x "$dir/$cmd" ] || continue
    [ "$(cd "$dir" && pwd)" = "$bin" ] && continue
    other=$(timeout 5 "$dir/$cmd" --help 2>&1 </dev/null)
    matches "$other" && { echo "FAIL $cmd: identify also matches $dir/$cmd"; fail=1; }
  done
  IFS=$oldifs
done
rm -f "${TMPDIR:-/tmp}/ident.$$"
[ $fail = 0 ] && echo "structured descriptions ok"
exit $fail
