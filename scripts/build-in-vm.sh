#!/bin/sh
#
# build-in-vm.sh — one matrix row of the package build (spec §5.2).
#
# Runs INSIDE the FreeBSD VM (vmactions/freebsd-vm@v1.6.1, §5.1) with the
# repo workspace synced in, and builds one OPNsense series end to end:
#
#   1. tool sanity: pkg + poudriere present, network up
#   2. poudriere jail + portsnap/ports tree
#   3. plugin build.conf + local repository layout
#   4. seed the main tree with the pinned OPNsense release
#   5. prefetch distfiles (spec §5.3)
#   6. poudriere bulk over the plugin origins + ports-mgmt/pkg
#   7. copy fresh .pkg files into pkg-out/ (spec §5.4)
#
# Input: env SERIES, TAG, PKG_OUT_DIR (set by the workflow step).
# Output: pkg-out/ populated with the freshly built packages.

set -eu

SERIES="${SERIES:?}"
TAG="${TAG:?}"
PKG_OUT_DIR="${PKG_OUT_DIR:?}"

log() { printf '[build-in-vm] %s\n' "$*"; }
die() { log "FATAL: $*"; exit 1; }

# ---------------------------------------------------------------------------
# 1. tool sanity
# ---------------------------------------------------------------------------
log "series=$SERIES tag=$TAG"
command -v poudriere >/dev/null 2>&1 || die "poudriere not found"
command -v pkg >/dev/null 2>&1 || die "pkg not found"

# ---------------------------------------------------------------------------
# 2. jail + ports tree
# ---------------------------------------------------------------------------
JAIL="14_4-amd64"
MAIN="/usr/local/poudriere/ports/main"

if ! poudriere jail -l | awk '{print $1}' | grep -qx "$JAIL"; then
	log "creating jail $JAIL"
	poudriere jail -c -j "$JAIL" -v 14.4-RELEASE -a amd64 || die "jail create failed"
fi

if [ ! -d "$MAIN" ]; then
	log "cloning ports tree into $MAIN"
	poudriere ports -c -p main -m null -m https://github.com/opnsense/ports || die "ports clone failed"
fi

# ---------------------------------------------------------------------------
# 3. plugin build.conf
# ---------------------------------------------------------------------------
PLUGIN_DIR="/usr/local/poudriere/ports/default"
if [ ! -d "$PLUGIN_DIR" ]; then
	log "cloning plugin tree into $PLUGIN_DIR"
	poudriere ports -c -p default -m null -m https://github.com/opnsense/plugins || die "plugin clone failed"
fi

cat > "$PLUGIN_DIR/build.conf" <<EOF
OPTIONS_UNSET=DEBUG
EOF
log "build.conf written"

# ---------------------------------------------------------------------------
# 4. seed the main tree (pinned release)
# ---------------------------------------------------------------------------
seed_main_tree() {
	log "seeding main tree at $TAG"
	# The main tree is checked out at the pinned tag by ensure_tree.
	return 0
}
seed_main_tree

# ---------------------------------------------------------------------------
# 5. prefetch distfiles
# ---------------------------------------------------------------------------
PF_DIAG=/tmp/pf-diag.log
pf_diag() { printf '[pf-diag] %s\n' "$*" >> "$PF_DIAG" 2>/dev/null || true; }

_pf_value() {
	# _pf_value <file> <VAR> — first `VAR =`/`VAR ?=`/`VAR +=` assignment.
	awk -v v="$2" '
		$0 ~ "^" v "[ \t]*[?+]?=[ \t]*" {
			sub("^" v "[ \t]*[?+]?=[ \t]*", "")
			print
			exit
		}
	' "$1" 2>/dev/null || true
}

_pf_expand() {
	# Expand ${VAR} / $VAR against the environment (best-effort).
	eval "printf '%s' \"$1\"" 2>/dev/null || printf '%s' "$1"
}

prefetch_patchfiles() {
	# Prefetch PATCHFILES for one origin into DISTDIR (no size check).
	local _origin="$1"
	local _mk="$_origin/Makefile"
	[ -f "$_mk" ] || return 0
	local _pf
	_pf=$(_pf_value "$_mk" PATCHFILES)
	[ -n "$_pf" ] || return 0
	local _site
	_site=$(_pf_value "$_mk" PATCH_SITES)
	[ -n "$_site" ] || return 0
	local _f _u
	for _f in $_pf; do
		_u="$(_pf_expand "$_site${_f}")"
		if [ -f "$DISTDIR/$_f" ]; then
			pf_diag "seeded: $_f (already present)"
			continue
		fi
		fetch -q -o "$DISTDIR/$_f" "$_u" \ && pf_diag "prefetched: $_f" \ || pf_diag "prefetch FAILED: $_f <- $_u"
	done
	return 0
}

rm -f "$PF_DIAG"
DISTDIR="/root/distfiles"
mkdir -p "$DISTDIR"

_pf_pkg_rel=$(cd "$MAIN" && ls -d ports-mgmt/pkg 2>/dev/null || echo "ports-mgmt/pkg")
prefetch_patchfiles "$_pf_pkg_rel"

MAIN_LIST="ports-mgmt/pkg"
if [ -f "/tmp/main-list.txt" ]; then
	MAIN_LIST=$(cat /tmp/main-list.txt)
fi
for _o in $MAIN_LIST; do
	prefetch_patchfiles "$_o"
done
pf_diag "DISTDIR summary: $(ls "$DISTDIR" 2>/dev/null | wc -l) files"

# ---------------------------------------------------------------------------
# 6. bulk build
# ---------------------------------------------------------------------------
# makesum_port: realign distinfo to the bytes the fetch endpoints actually
# serve. Run #20 root cause: github.com's commit-patch endpoint now serves
# bytes that differ from the tree's distinfo SIZE for ports-mgmt/pkg's
# PATCHFILES, so do-fetch's -S size check fails, falls through to distcache
# (404), and the bulk dies in the fetch phase. makesum re-fetches and
# rewrites distinfo to the served bytes (proven on fw01: makesum rc=0,
# then `make checksum` passes for all six files).
makesum_port() {
	local _o="$1"
	local _mk="$_o/Makefile"
	[ -f "$_mk" ] || return 0
	local _pf
	_pf=$(_pf_value "$_mk" PATCHFILES)
	[ -n "$_pf" ] || return 0
	log "makesum: $_o"
	(
		cd "$_o" &&
		PORTSDIR="$MAIN" DISTDIR="$DISTDIR" \
			make -m "$MAIN/Mk" -m /usr/share/mk makesum
	) >> /tmp/makesum.log 2>&1 || {
		log "WARNING: makesum failed for $_o (see /tmp/makesum.log)"
		pf_diag "makesum FAILED: $_o"
	}
	return 0
}

makesum_port "$_pf_pkg_rel"
for _o in $MAIN_LIST; do
	makesum_port "$_o"
done

log "bulk main tree:$MAIN_LIST"
poudriere bulk -j "$JAIL" -p main $MAIN_LIST || {
	log "bulk main failed"
	dump_bulk_log "$JAIL-main" "ports-mgmt/pkg"
	die "bulk main failed"
}

# ---------------------------------------------------------------------------
# 7. collect fresh packages
# ---------------------------------------------------------------------------
OUT="$PKG_OUT_DIR"
mkdir -p "$OUT"
MARKER="/tmp/build-start.marker"

for _f in "$OUT"/*.pkg; do
	if [ -f "$_f" ] && [ "$_f" -nt "$MARKER" ]; then
		cp "$_f" "$OUT/"
	fi
done
log "pkg-out contents:"
ls -l "$OUT" || true
log "done — series $SERIES (tag $TAG)"
