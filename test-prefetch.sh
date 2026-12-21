#!/bin/sh
# test-prefetch.sh — prototype harness for build-in-vm.sh's prefetch fix.
# Extracts the prefetch machinery VERBATIM from the uploaded script, then
# runs it against the real ports-mgmt/pkg and security/softether5 Makefiles
# at tag 26.1.11 (the same files the VM's poudriere tree carries), with a
# real DISTDIR and real fetch. Verifies fix wave 6 on FreeBSD itself.
set -eu
BASE=/tmp/se-proto
SCRIPT="$BASE/build-in-vm.sh"
[ -f "$SCRIPT" ] || { echo "missing $SCRIPT" >&2; exit 1; }

# Pull the functions out of the uploaded script so we test the real code,
# not a copy. Multi-line bodies end with a column-0 '}' — but die() and
# log() are single-line definitions, so a start line that already ends
# with '}' is taken as-is (run 1: the old extractor swallowed everything
# after log() up to the next column-0 '}', sourcing a die call before
# die existed — exit 127).
rm -f "$BASE/fns.sh"
for _fn in pf_diag log die _pf_value _pf_expand prefetch_patchfiles; do
	awk -v fn="$_fn" '
		index($0, fn "() {") == 1 {
			if ($0 ~ /\}[[:space:]]*$/) { print; next }
			inf = 1
			print
			next
		}
		inf { print }
		inf && /^}/ { inf = 0 }
	' "$SCRIPT" >> "$BASE/fns.sh"
done
# shellcheck disable=SC1090
. "$BASE/fns.sh"

PF_DIAG="$BASE/pf-diag.log"
rm -f "$PF_DIAG"
DISTDIR="$BASE/distfiles"
rm -rf "$DISTDIR"
mkdir -p "$DISTDIR" \
	"$BASE/ports/main/ports-mgmt/pkg" \
	"$BASE/ports/main/security/softether5"

TAG=26.1.11
fetch -q -o "$BASE/ports/main/ports-mgmt/pkg/Makefile" \
	"https://raw.githubusercontent.com/opnsense/ports/$TAG/ports-mgmt/pkg/Makefile"
fetch -q -o "$BASE/ports/main/security/softether5/Makefile" \
	"https://raw.githubusercontent.com/opnsense/ports/$TAG/security/softether5/Makefile"
echo "makefiles fetched:"
ls -l "$BASE/ports/main/ports-mgmt/pkg/Makefile" "$BASE/ports/main/security/softether5/Makefile"

prefetch_patchfiles "$BASE/ports/main/ports-mgmt/pkg"
prefetch_patchfiles "$BASE/ports/main/security/softether5"

echo "--- pf-diag ---"
cat "$PF_DIAG" 2>/dev/null || true
echo "--- DISTDIR ---"
ls -l "$DISTDIR" 2>/dev/null || true
NPATCH=$(ls "$DISTDIR" 2>/dev/null | grep -c '\.patch$' || true)
echo "patch files in DISTDIR: ${NPATCH:-0} (expect 11: 5 pkg + 6 softether5)"
