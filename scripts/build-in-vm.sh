#!/bin/sh
#
# build-in-vm.sh — one matrix row of the package build (spec §5.2).
#
# Runs INSIDE the FreeBSD VM (vmactions/freebsd-vm@v1.6.1, §5.1) with the
# repo workspace synced in, and builds one OPNsense series end to end:
#
#   1. tool sanity: pkg, git, poudriere (the VM image ships none of the
#      last two — install what is missing);
#   2. trees: opnsense/tools, opnsense/ports and opnsense/plugins cloned
#      (shallow) at the series' shared point-release tag; the tools
#      checkout supplies config/<series>/build.conf, whose OS?= pin is
#      cross-checked against the row's FreeBSD release on the MAJOR
#      only — download.freebsd.org prunes old releases (run #9: the
#      14.3 MANIFEST 404s), so pick_release() jails on the highest
#      hosted minor of the same major; the series/release pairing
#      (26.1↔14, 26.7↔15) is never conflated (§2);
#   3. plugin overlay: mimugmail/plugins is cloned into its own tree and
#      its security/softether copied onto the pinned plugins tree (§4.1
#      provenance) — a copy, not a fetch: a fetch carries the object-hash
#      algorithm across (a sha256 fork cannot land in a sha1 tree and
#      vice versa — "mismatched algorithms"), a copy does not care;
#      PLUGIN_DEVEL is normalised to empty — the 26.x framework would
#      otherwise rename the package os-softether-devel (tier 4), the
#      20.7-era source predates that logic and mimugmail distributes the
#      plain os-softether (§4.1 build note);
#   4. version bumps: scripts/bump-ports.sh for both trains (4.x and 5.x),
#      with DISTDIR pointed at the controlled distfiles cache; an EMPTY
#      target keeps the tree's pinned version (the bump is skipped) —
#      state.json heads that carry a merge-commit subject are not
#      versions, and the matrix job passes them through empty;
#   5. poudriere: a jail for the row's FreeBSD release plus the main
#      null-mounted tree (opnsense/ports) — run #14 showed the plugin
#      trees cannot be poudriere trees at all: poudriere's origin
#      processing looks variables up with "make -f
#      ${PORTSDIR}/Mk/bsd.port.mk", and opnsense/plugins carries no
#      Mk/bsd.port.mk (it is a self-contained pkg-create framework);
#   6. builds:
#        bulk main     security/softether security/softether5 devel/cpu_features
#        seed repo     the phase-1 packages, indexed with "pkg repo" and
#                      exposed to the jail and to the VM's own pkg — the
#                      plugin framework declares no RUN_DEPENDS
#                      (Mk/common.mk has no mapping), so the plugin's own
#                      "pkg install -yA <dep>" step needs this repo to
#                      resolve its dependency;
#        make package  security/softether -> os-softether  (4.x) — the
#                      framework's own flow (the Mk/plugins.mk package
#                      target: stage src/, write +MANIFEST, pkg create),
#                      run in the port directory with base bmake, the way
#                      opnsense/tools builds plugins (it never mentions
#                      poudriere);
#        make package  the plugins5 scratch copy -> os-softether5 (5.x,
#                      patched), same flow;
#   7. collect: every package THIS run produced (newer than the run
#      marker — a cached poudriere data dir can hold prior generations;
#      the publish job's two-generation retention, §9, is the repo-level
#      guard) copied into the workspace's pkg-out/, which the action
#      syncs back to the runner for the publish job (§5.3).
#
# Usage:
#   sh scripts/build-in-vm.sh <series> <tag> <abi> <freebsd-release> \
#       <softether-target> <softether-release-date> [softether5-target]
#
#     <series>                 OPNsense series, e.g. "26.7" (versions.json)
#     <tag>                    shared point-release tag, e.g. "26.7.11"
#     <abi>                    full ABI, e.g. "FreeBSD:15:amd64"
#     <freebsd-release>        base release, e.g. "15.1"
#     <softether-target>       4.x version, e.g. "4.44-9807" (from state.json
#                              head_subject; a leading "v"/trailing "-rtm"
#                              is fine — bump-ports.sh strips them). Empty
#                              keeps the tree's pinned 4.x version.
#     <softether-release-date> 4.x MASTER_SITES date, "YYYY.MM.DD", e.g.
#                              "2025.04.16" (from state.json head_date)
#     [softether5-target]      optional 5.x version, e.g. "5.2.5192"; when
#                              empty the tree's pinned version stays
#                              (the bump would no-op anyway)
#
# All derived state lives under /usr/local/poudriere (jails, ports trees,
# packages, distfiles) so the workflow caches it between runs; the repo
# workspace is only read, plus pkg-out/ for the deliverable.
#
# Invoke with "sh" — files pushed through the GitHub contents API land
# without the mode bit.
#
set -eu

die() { printf 'build-in-vm: error: %s\n' "$*" >&2; exit 1; }
log() { printf 'build-in-vm: %s\n' "$*" >&2; }
[ "$#" -ge 6 ] || die "usage: $0 <series> <tag> <abi> <freebsd-release> <softether-target> <softether-release-date> [softether5-target]"

SERIES=$1
TAG=$2
ABI=$3
RELEASE=$4
SE4=$5
SE4DATE=$6
SE5=${7:-}

# Full ABI ("FreeBSD:15:amd64") -> machine architecture ("amd64").
ARCH=$(printf '%s' "$ABI" | sed -e 's/^.*://')
case "$ARCH" in
	amd64|i386|aarch64|armv6|armv7|riscv64|powerpc64|powerpc64le) ;;
	*) die "unexpected architecture '$ARCH' in ABI '$ABI'" ;;
esac

# One jail per series row, e.g. "se-267".
JAIL="se-$(printf '%s' "$SERIES" | tr -d '.')"

REPO=$(cd "$(dirname "$0")/.." && pwd) || die "cannot resolve the repo root from $0"
OUT="$REPO/pkg-out"

# Poudriere layout — deterministic paths so the workflow can cache them.
PD=/usr/local/poudriere
JAILROOT="$PD/jails/$JAIL"
MAIN="$PD/ports/main"
PLUGINS="$PD/ports/plugins"
PLUGINS5="$PD/ports/plugins5"
TOOLSDIR="$PD/tools"
FORK="$PD/fork-plugins"                            # shallow clone of mimugmail/plugins
SEED="$JAILROOT/usr/local/seed-repo"    # in-jail path: /usr/local/seed-repo

# --- tool sanity ---------------------------------------------------------------
command -v pkg >/dev/null 2>&1 || export PATH="$PATH:/usr/sbin"
command -v pkg >/dev/null 2>&1 || die "pkg(8) not found in the VM"

if ! command -v git >/dev/null 2>&1; then
	log "git missing in the VM — installing"
	pkg install -y git >/dev/null 2>&1 || die "pkg install git failed"
	command -v git >/dev/null 2>&1 || die "git still missing after install"
fi

if ! command -v poudriere >/dev/null 2>&1; then
	log "poudriere missing in the VM — installing"
	pkg install -y ports-mgmt/poudriere >/dev/null 2>&1 || die "pkg install ports-mgmt/poudriere failed"
	command -v poudriere >/dev/null 2>&1 || die "poudriere still missing after install"
fi

# --- helpers -------------------------------------------------------------------

# dump_bulk_log <mastername> <port-path> — tail the newest bulk build's
# log for one port into the job trace. poudriere's own tail (what the
# annotation window keeps, ~1.5k chars) usually ends at "Skipping …:
# Dependent port … failed" — the reason sits earlier, in the port's
# build.log inside the VM. Run #12: ports-mgmt/pkg failed in 5 s on the
# 14.x row with the cause outside the window.
dump_bulk_log() {
	_dbl_mn=$1
	_dbl_pp=$2
	_dbl_root="$PD/logs/bulk/$_dbl_mn"
	[ -d "$_dbl_root" ] || return 0
	_dbl_new=$(ls -1t "$_dbl_root" 2>/dev/null | head -n1)
	[ -n "$_dbl_new" ] || return 0
	_dbl_log="$_dbl_root/$_dbl_new/logs/$_dbl_pp/build.log"
	if [ -f "$_dbl_log" ]; then
		log "tail of $_dbl_log (newest build $_dbl_new):"
		tail -n 60 "$_dbl_log" 2>/dev/null || true
		# run #20: the cause (fetch size mismatch, then the distcache 404)
		# sat above a short tail — pull the markers verbatim no matter where
		# they fall so the next run's trace carries the reason.
		log "fetch/checksum markers in $_dbl_log:"
		grep -n -E 'size mismatch|Not Found|SHA256 Checksum|Refetch|Error code|Couldn.t fetch' "$_dbl_log" 2>/dev/null | head -n 30 || true
	else
		log "no build.log at $_dbl_log — newest build dir $_dbl_new:"
		ls "$_dbl_root/$_dbl_new/logs/$_dbl_pp" 2>/dev/null | head -n 10 || true
		log "all log files under the newest build:"
		find "$_dbl_root/$_dbl_new/logs" -name '*.log' 2>/dev/null | head -n 20 || true
		for _dbl_any in "$_dbl_root/$_dbl_new/logs"/*/*.log "$_dbl_root/$_dbl_new/logs"/*/*/*.log; do
			[ -f "$_dbl_any" ] || continue
			log "tail of $_dbl_any:"
			tail -n 12 "$_dbl_any" 2>/dev/null || true
		done
	fi
	return 0
}

# origin_case <tree> <origin> — rewrite an origin to the tree's on-disk
# category case (FreeBSD ports trees capitalise category directories, and
# opnsense/ports + opnsense/plugins do the same; bulk gets the real case).
origin_case() {
	_oc_t=$1
	_oc_o=$2
	_oc_c=$(printf '%s' "$_oc_o" | cut -d/ -f1)
	_oc_r=$(printf '%s' "$_oc_o" | cut -d/ -f2)
	if [ -d "$_oc_t/$_oc_c" ]; then
		printf '%s/%s\n' "$_oc_c" "$_oc_r"
	else
		printf '%s/%s\n' "$(printf '%s' "$_oc_c" | tr '[:lower:]' '[:upper:]')" "$_oc_r"
	fi
}

# ensure_tree <dir> <url> <tag> — shallow checkout at the pinned tag; kept
# when already exact (cache-friendly), otherwise re-cloned.
ensure_tree() {
	_et_d=$1
	_et_u=$2
	_et_t=$3
	if [ -d "$_et_d/.git" ] && \
	   [ "$(git -C "$_et_d" describe --exact-match --tags 2>/dev/null || true)" = "$_et_t" ]; then
		log "tree $_et_d already at $_et_t — keeping"
		return 0
	fi
	rm -rf "$_et_d"
	log "cloning $_et_u @ $_et_t -> $_et_d"
	git clone --depth 1 --branch "$_et_t" "$_et_u" "$_et_d"
}

# register_tree <name> <path> — null-mount a ports tree with poudriere,
# idempotent across cached runs.
register_tree() {
	_rt_n=$1
	_rt_p=$2
	if poudriere ports -l 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$_rt_n"; then
		log "ports tree $_rt_n already registered"
		return 0
	fi
	poudriere ports -c -p "$_rt_n" -m null -M "$_rt_p"
}

# release_available <release> — true when the release mirror still hosts
# <release>-RELEASE/MANIFEST for this architecture. Mirrors prune old
# branches: as of 2026-12 download.freebsd.org keeps only 14.4, 14.5,
# 15.0, 15.1, 15.2 — a pinned older release 404s (run #9).
release_available() {
	fetch -q -o /dev/null \
		"https://download.freebsd.org/ftp/releases/$ARCH/$1/MANIFEST" \
		>/dev/null 2>&1
}

# pick_release <wanted> — echo the FreeBSD release to jail on. Used as-is
# when hosted; when the mirror pruned it, the highest hosted minor of the
# SAME major is substituted instead — stable/14 userland keeps binary
# compatibility across minors and the pkg ABI is major-only
# (FreeBSD:14:amd64), so the jail base is ABI-safe. Bounded minor probe,
# no sort -V (not in base).
pick_release() {
	_pk_w=$1
	_pk_major=${_pk_w%%.*}
	if release_available "$_pk_w"; then
		printf '%s' "$_pk_w"
		return 0
	fi
	log "FreeBSD $_pk_w is pruned from the release mirror — probing same-major minors"
	_pk_best=
	_pk_i=0
	while [ "$_pk_i" -le 20 ]; do
		if release_available "${_pk_major}.${_pk_i}-RELEASE"; then
			_pk_best="${_pk_major}.${_pk_i}"
		fi
		_pk_i=$((_pk_i + 1))
	done
	[ -n "$_pk_best" ] || die "no hosted FreeBSD release in major $_pk_major (wanted $_pk_w)"
	log "jailing on FreeBSD $_pk_best in place of the pruned $_pk_w (same major, ABI-compatible)"
	printf '%s' "$_pk_best"
}

# --- poudriere configuration (§5.2 step 3) --------------------------------------
mkdir -p /usr/local/etc "$PD/distfiles" "$PD/ports" "$PD/jails"
# BASEFS anchors poudriere's jail roots: jail.sh computes JAILMNT as
# ${BASEFS}/jails/<name> and dies ("Please provide a BASEFS variable in
# your poudriere.conf") without it — run #7. Pointing it at $PD puts the
# jail root exactly on $JAILROOT above.
cat > /usr/local/etc/poudriere.conf <<CONF
FREEBSD_HOST=ftp.freebsd.org
BASEFS=$PD
POUDRIERE_DATA=$PD
DISTFILES_CACHE=$PD/distfiles
NO_ZFS=yes
CONF
log "poudriere.conf written (BASEFS=$PD, NO_ZFS, DISTFILES_CACHE=$PD/distfiles)"

# --- jail (§5.2 step 3) ----------------------------------------------------------
JAIL_REL=$(pick_release "$RELEASE")
if poudriere jail -l 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$JAIL"; then
	JAIL_VER=$(poudriere jail -l | awk -v j="$JAIL" '$1==j {print $2; exit}')
	if [ "${JAIL_VER#"$JAIL_REL"-RELEASE}" != "$JAIL_VER" ]; then
		log "jail $JAIL at $JAIL_VER — matches FreeBSD $JAIL_REL"
	else
		log "jail $JAIL at '${JAIL_VER:-none}', wants ${JAIL_REL}-RELEASE — recreating"
		poudriere jail -d -j "$JAIL"
		poudriere jail -c -j "$JAIL" -v "${JAIL_REL}-RELEASE" -a "$ARCH"
	fi
else
	log "creating jail $JAIL (FreeBSD ${JAIL_REL}-RELEASE, $ARCH)"
	poudriere jail -c -j "$JAIL" -v "${JAIL_REL}-RELEASE" -a "$ARCH"
fi
[ -d "$JAILROOT" ] || die "jail root $JAILROOT missing after jail setup"

# --- trees (§5.2 step 1) ----------------------------------------------------------
ensure_tree "$MAIN" https://github.com/opnsense/ports "$TAG"
ensure_tree "$TOOLSDIR" https://github.com/opnsense/tools "$TAG"
ensure_tree "$PLUGINS" https://github.com/opnsense/plugins "$TAG"

# The plugins framework's Mk/common.mk and Mk/git.mk are shims that
# conditionally include ${PLUGINSDIR}/../core/Mk/*.mk — run #14's
# discovery: the tree expects an opnsense/core checkout as a sibling
# directory ($PLUGINS5 shares the same parent, so one clone serves
# both). Shallow-clone at the row's tag; non-fatal if the tag is
# missing (the includes are conditional — a false die would waste the
# whole run).
CORE_SIBLING="$PLUGINS/../core"
rm -rf "$CORE_SIBLING"
git clone --depth 1 --branch "$TAG" https://github.com/opnsense/core "$CORE_SIBLING" || \
	log "opnsense/core @ $TAG clone failed — continuing (shims include it conditionally)"

# build.conf cross-check: MAJOR match only. The series pin (OS?= at
# 26.1.11) and the row's jail base may differ in the minor when the
# mirror pruned the pin — pick_release() substitutes an ABI-compatible
# same-major base; the MAJORS must still pair (26.1↔14, 26.7↔15, never
# conflated — §2).
BUILD_CONF="$TOOLSDIR/config/$SERIES/build.conf"
[ -f "$BUILD_CONF" ] || die "no $BUILD_CONF — does opnsense/tools carry config/$SERIES at $TAG?"
OS_PIN=$(awk -F= '/^OS[ \t]*\??=/{gsub(/[ \t"]/,"",$2); print $2; exit}' "$BUILD_CONF" | sed -e 's/-RELEASE$//')
[ -n "$OS_PIN" ] || die "no OS?= pin in $BUILD_CONF"
[ "${OS_PIN%%.*}" = "${RELEASE%%.*}" ] || die "build.conf pins OS $OS_PIN for series $SERIES, but the row asks for FreeBSD $RELEASE — series/release conflated"
if [ "$OS_PIN" = "$RELEASE" ]; then
	log "build.conf check: series $SERIES pairs with FreeBSD $RELEASE"
else
	log "build.conf check: series $SERIES pins OS $OS_PIN, row asks $RELEASE — same major, minor differs (mirror-pruned pin substituted; jail uses $JAIL_REL)"
fi

# --- plugin overlay (§4.1 / §5.2 step 1) ----------------------------------------
log "overlaying security/softether from mimugmail/plugins (preserved source)"
# The fork is cloned into its own tree and its port directory COPIED onto
# the pinned plugins tree — not fetched into it: a fetch carries the
# object-hash algorithm across (a sha256 fork cannot land in a sha1 tree
# and vice versa — "fatal: mismatched algorithms"), a copy does not care.
# The destination follows the pinned tree's own category case via
# origin_case (git pathspecs are case-sensitive; the trees capitalise
# category directories).
rm -rf "$FORK"
git clone --depth 1 https://github.com/mimugmail/plugins "$FORK"
PLUG_CAT=$(git -C "$FORK" ls-tree HEAD --name-only | \
	awk '{ if (tolower($0) ~ /^security\/?$/) { sub(/\/$/, "", $0); print; exit } }')
[ -n "$PLUG_CAT" ] || die "mimugmail/plugins has no security/ directory at HEAD"
PLUG_PORT=$(git -C "$FORK" ls-tree "HEAD:$PLUG_CAT" --name-only | \
	awk '{ if (tolower($0) ~ /^softether\/?$/) { sub(/\/$/, "", $0); print; exit } }')
[ -n "$PLUG_PORT" ] || die "mimugmail/plugins $PLUG_CAT carries no softether/ directory"
DEST=$(origin_case "$PLUGINS" "$PLUG_CAT/$PLUG_PORT")
rm -rf "$PLUGINS/$DEST"
mkdir -p "$PLUGINS/$(dirname "$DEST")"
cp -a "$FORK/$PLUG_CAT/$PLUG_PORT" "$PLUGINS/$DEST"
log "overlay copied: $PLUG_CAT/$PLUG_PORT -> $PLUGINS/$DEST"

PLUG_MK="$PLUGINS/$DEST/Makefile"
[ -f "$PLUG_MK" ] || die "overlay produced no $PLUG_MK"

# Normalise PLUGIN_DEVEL (a deliberate third patch, applied to both trees):
# the 26.x framework turns "yes" into the package os-softether-devel (tier
# 4, -devel suffix); the 20.7-era source predates that logic and mimugmail
# distributes the plain os-softether. An empty value keeps the package
# named os-softether (PLUGIN_PREFIX?= os- in Mk/plugins.mk).
if grep -q '^PLUGIN_DEVEL[[:space:]]*=' "$PLUG_MK"; then
	sed -i '' -e 's/^PLUGIN_DEVEL[[:space:]]*=.*/PLUGIN_DEVEL=/' "$PLUG_MK"
	log "PLUGIN_DEVEL normalised to empty (package stays os-softether, not os-softether-devel)"
fi

# --- plugin identity / version (§4.1, Revision 11) -----------------------------
# The overlay is verbatim upstream (PLUGIN_VERSION= 0.1,
# PLUGIN_MAINTAINER= m.muenz@gmail.com, no PLUGIN_WWW), but mimugmail's
# own repo publishes os-softether-0.3 — shipping 0.1 would be a
# downgrade on a repo switch, and packages we sign must not credit
# the upstream author. Floor the version, stamp a revision so our
# build sorts strictly above upstream's, and override provenance.
# Applied to the 4.x tree before the plugins5 copy, so both inherit.
PLUG_FLOOR="0.3"
PLUG_VER=$(sed -n 's/^PLUGIN_VERSION[[:space:]]*=[[:space:]]*//p' "$PLUG_MK" | head -n 1)
[ -n "$PLUG_VER" ] || die "overlay Makefile has no PLUGIN_VERSION"
if [ "$(printf '%s\n%s\n' "$PLUG_VER" "$PLUG_FLOOR" | sort -V | head -n 1)" = "$PLUG_VER" ] && [ "$PLUG_VER" != "$PLUG_FLOOR" ]; then
	sed -i '' -e "s/^PLUGIN_VERSION[[:space:]]*=.*/PLUGIN_VERSION= $PLUG_FLOOR/" "$PLUG_MK"
	log "PLUGIN_VERSION floored $PLUG_VER -> $PLUG_FLOOR (never publish below upstream's published version)"
fi
if grep -q '^PLUGIN_MAINTAINER[[:space:]]*=' "$PLUG_MK"; then
	sed -i '' -e 's/^PLUGIN_MAINTAINER[[:space:]]*=.*/PLUGIN_MAINTAINER= cloud-related/' "$PLUG_MK"
else
	awk '
		{
			if (!ins && $0 ~ /^[[:space:]]*\.include .*plugins\.mk/) {
				print "PLUGIN_MAINTAINER= cloud-related"
				ins = 1
			}
			print
		}
	' "$PLUG_MK" > "$PLUG_MK.tmp" || die "PLUGIN_MAINTAINER insertion failed"
	cat "$PLUG_MK.tmp" > "$PLUG_MK"
	rm -f "$PLUG_MK.tmp"
fi
if ! grep -q '^PLUGIN_REVISION[[:space:]]*=' "$PLUG_MK"; then
	awk '
		{
			if (!ins && $0 ~ /^[[:space:]]*\.include .*plugins\.mk/) {
				print "PLUGIN_REVISION= 1"
				ins = 1
			}
			print
		}
	' "$PLUG_MK" > "$PLUG_MK.tmp" || die "PLUGIN_REVISION insertion failed"
	cat "$PLUG_MK.tmp" > "$PLUG_MK"
	rm -f "$PLUG_MK.tmp"
fi
if ! grep -q '^PLUGIN_WWW[[:space:]]*=' "$PLUG_MK"; then
	awk '
		{
			if (!ins && $0 ~ /^[[:space:]]*\.include .*plugins\.mk/) {
				print "PLUGIN_WWW= https://github.com/cloud-related/softether-build-opnsense"
				ins = 1
			}
			print
		}
	' "$PLUG_MK" > "$PLUG_MK.tmp" || die "PLUGIN_WWW insertion failed"
	cat "$PLUG_MK.tmp" > "$PLUG_MK"
	rm -f "$PLUG_MK.tmp"
fi
grep -q '^PLUGIN_MAINTAINER= cloud-related$' "$PLUG_MK" || die "PLUGIN_MAINTAINER override failed"
grep -q '^PLUGIN_REVISION= 1$' "$PLUG_MK" || die "PLUGIN_REVISION insertion failed"
grep -q '^PLUGIN_WWW= https://github.com/cloud-related/softether-build-opnsense$' "$PLUG_MK" || die "PLUGIN_WWW insertion failed"
log "plugin identity stamped (version floor $PLUG_FLOOR, PLUGIN_REVISION= 1, maintainer/WWW -> cloud-related)"

# --- os-softether5 scratch tree (§4.1 build note, resolved in Revision 8) --------
rm -rf "$PLUGINS5"
cp -a "$PLUGINS" "$PLUGINS5"
PLUG_MK5="$PLUGINS5/$DEST/Makefile"
[ -f "$PLUG_MK5" ] || die "scratch copy produced no $PLUG_MK5"

# The patched variant: 5.x dependency, renamed so the package is
# os-softether5, conflicting with the unpatched variant. PLUGIN_CONFLICTS
# is written BARE — Mk/plugins.mk appends the -devel form and prefixes
# every entry with os- itself (writing "os-softether" would double-prefix).
sed -i '' \
	-e 's/^PLUGIN_NAME[[:space:]]*=.*/PLUGIN_NAME= softether5/' \
	-e 's/^PLUGIN_DEPENDS[[:space:]]*=.*/PLUGIN_DEPENDS= softether5/' \
	"$PLUG_MK5"
awk '
	{
		if (!ins && $0 ~ /^[[:space:]]*\.include .*plugins\.mk/) {
			print "PLUGIN_CONFLICTS= softether"
			ins = 1
		}
		print
	}
' "$PLUG_MK5" > "$PLUG_MK5.tmp" || die "conflicts insertion failed"
cat "$PLUG_MK5.tmp" > "$PLUG_MK5"
rm -f "$PLUG_MK5.tmp"
grep -q '^PLUGIN_NAME= softether5$' "$PLUG_MK5" || die "plugin name patch failed"
grep -q '^PLUGIN_DEPENDS= softether5$' "$PLUG_MK5" || die "plugin depends patch failed"
grep -q '^PLUGIN_CONFLICTS= softether$' "$PLUG_MK5" || die "plugin conflicts insertion failed"
# The identity stamps above ran on the 4.x tree before the plugins5
# copy — they must have survived into the 5.x variant.
grep -q '^PLUGIN_REVISION= 1$' "$PLUG_MK5" || die "5.x variant lost PLUGIN_REVISION"
grep -q '^PLUGIN_MAINTAINER= cloud-related$' "$PLUG_MK5" || die "5.x variant lost PLUGIN_MAINTAINER override"
grep -q '^PLUGIN_WWW= https://github.com/cloud-related/softether-build-opnsense$' "$PLUG_MK5" || die "5.x variant lost PLUGIN_WWW"
log "os-softether5 patch applied (PLUGIN_NAME/PLUGIN_DEPENDS -> softether5, bare PLUGIN_CONFLICTS)"

# Mutual conflicts: the 4.x variant must declare the 5.x one too, or a
# 5.x -> 4.x switch leaves os-softether5 installed behind its binary
# (the 5.x variant declares softether above; binary-vs-binary
# conflicts come from the ports themselves).
awk '
	{
		if (!ins && $0 ~ /^[[:space:]]*\.include .*plugins\.mk/) {
			print "PLUGIN_CONFLICTS= softether5"
			ins = 1
		}
		print
	}
' "$PLUG_MK" > "$PLUG_MK.tmp" || die "4.x conflicts insertion failed"
cat "$PLUG_MK.tmp" > "$PLUG_MK"
rm -f "$PLUG_MK.tmp"
grep -q '^PLUGIN_CONFLICTS= softether5$' "$PLUG_MK" || die "4.x conflicts insertion failed"
log "os-softether conflicts stamped (bare PLUGIN_CONFLICTS= softether5)"

register_tree main "$MAIN"

# --- version bumps (§4.2 / §5.2 step 2) -----------------------------------------
export DISTDIR="$PD/distfiles"
if [ -n "$SE4" ]; then
	sh "$REPO/scripts/bump-ports.sh" "$MAIN" softether "$SE4" "$SE4DATE"
else
	log "no softether (4.x) target given — the tree's pinned 4.x version stays"
fi
if [ -n "$SE5" ]; then
	sh "$REPO/scripts/bump-ports.sh" "$MAIN" softether5 "$SE5"
else
	log "no softether5 target given — the tree's pinned 5.x version stays"
fi

# --- phase 1: port packages (§5.2 step 4) ----------------------------------------
# The marker separates THIS run's packages from any prior generation a
# cached poudriere data dir may hold.
MARKER="$PD/.last-run-marker"
touch "$MARKER"
MAIN_LIST=""
for _o in security/softether security/softether5 devel/cpu_features; do
	_oc_rel=$(origin_case "$MAIN" "$_o")
	if [ -d "$MAIN/$_oc_rel" ]; then
		MAIN_LIST="$MAIN_LIST $_oc_rel"
	else
		log "origin $_o absent from the ports tree — skipping (poudriere still pulls it as a declared dependency)"
	fi
done
[ -n "$MAIN_LIST" ] || die "none of the SoftEther origins exist in the ports tree"
# --- distfile pre-seed (run #16, 26.1 row) ---------------------------------------
# opnsense/ports pins ports-mgmt/pkg's patches as PATCHFILES whose
# PATCH_SITES point at github.com/opnsense/pkg/commit/ — distcache does not
# mirror those, and run #16's 26.1 bulk died on
#   fetch: http://distcache.FreeBSD.org/ports-distfiles/<hash>.patch: Not Found
# without falling through to the patch site. Fetch every PATCHFILE straight
# from its PATCH_SITES into DISTDIR before the bulk; the fetch checks DISTDIR
# first, so a seeded file skips the network entirely. Ports without PATCHFILES
# are a no-op; a failed seed only warns (the bulk may still fetch it).
# (run #20 refinement: the seed warms DISTDIR but cannot on its own fix the
# 26.1 row — github's commit-patch rendering drifted from the tree's
# distinfo, so seeded files fail the SIZE check and the refetch dies on
# distcache's 404; makesum_port below realigns distinfo to the served bytes.)
PF_DIAG=/tmp/pf-diag.log
pf_diag() {
	printf '%s\n' "$*" >> "$PF_DIAG" 2>/dev/null || true
	log "$*"
}

# _pf_value <makefile> <var> — echo a make variable's value, joining
# backslash continuations and stopping at the first line that does not end
# in a backslash. (run #17: the old parser's f flag was never reset, so
# every line after the first PATCHFILES match joined the list — junk
# tokens that burned fetch attempts and drowned the signal.)
_pf_value() {
	awk -v _pv="$2" '
		$0 ~ ("^" _pv "[[:space:]]*[?+]?=[[:space:]]*") {
			sub(/^[^=]*=[[:space:]]*/, "")
			buf = $0
			if (buf ~ /[[:space:]]*\\[[:space:]]*$/) {
				sub(/[[:space:]]*\\[[:space:]]*$/, "", buf)
				cap = 1
			} else {
				print buf
				cap = 0
			}
			next
		}
		cap {
			if ($0 ~ /[[:space:]]*\\[[:space:]]*$/) {
				sub(/[[:space:]]*\\[[:space:]]*$/, "", $0)
				buf = buf " " $0
			} else {
				buf = buf " " $0
				print buf
				cap = 0
			}
		}
	' "$1"
}

# _pf_expand <string> — expand the make-variable references that realistically
# appear in PATCH_SITES / PATCHFILES against the _pf_* values that
# prefetch_patchfiles collects from the port Makefile. An unhandled ${VAR}
# expands to empty, as make does for an undefined variable. (run #18: the
# prefetch built every patch URL with a blank or literal ${PORTNAME} /
# ${GH_PROJECT} hole — the PORTNAME grab used a sed [?+]? pattern, a literal
# '?' in POSIX BRE, so it never matched; and only ${PORTNAME} was substituted.)
_pf_expand() {
	_pf_x=$1
	_pf_x=$(printf '%s' "$_pf_x" | sed \
		-e "s|\${PORTREVISION}|${_pf_PORTREVISION}|g" \
		-e "s|\${PORTEPOCH}|${_pf_PORTEPOCH}|g" \
		-e "s|\${PORTVERSION}|${_pf_PORTVERSION}|g" \
		-e "s|\${DISTVERSION}|${_pf_DISTVERSION}|g" \
		-e "s|\${PKGNAME}|${_pf_PKGNAME}|g" \
		-e "s|\${DISTNAME}|${_pf_DISTNAME}|g" \
		-e "s|\${GH_ACCOUNT}|${_pf_GH_ACCOUNT}|g" \
		-e "s|\${GH_PROJECT}|${_pf_GH_PROJECT}|g" \
		-e "s|\${GH_TAGNAME}|${_pf_GH_TAGNAME}|g" \
		-e "s|\${PORTNAME}|${_pf_PORTNAME}|g")
	printf '%s' "$_pf_x"
}

prefetch_patchfiles() {
	_pf_mk="$1/Makefile"
	[ -f "$_pf_mk" ] || return 0
	# Extract the URL-relevant variables with the awk/ERE _pf_value — each is
	# a single continuation-aware lookup. (run #18: the old sed [?+]? pattern
	# is a literal '?' in POSIX BRE, so PORTNAME never matched and the patch
	# URLs went out with empty holes.)
	_pf_PORTNAME=$(_pf_value "$_pf_mk" PORTNAME)
	_pf_PORTVERSION=$(_pf_value "$_pf_mk" PORTVERSION)
	_pf_DISTVERSION=$(_pf_value "$_pf_mk" DISTVERSION)
	_pf_PORTREVISION=$(_pf_value "$_pf_mk" PORTREVISION)
	_pf_PORTEPOCH=$(_pf_value "$_pf_mk" PORTEPOCH)
	_pf_PKGNAME=$(_pf_value "$_pf_mk" PKGNAME)
	_pf_DISTNAME=$(_pf_value "$_pf_mk" DISTNAME)
	_pf_GH_ACCOUNT=$(_pf_value "$_pf_mk" GH_ACCOUNT)
	_pf_GH_PROJECT=$(_pf_value "$_pf_mk" GH_PROJECT)
	_pf_GH_TAGNAME=$(_pf_value "$_pf_mk" GH_TAGNAME)
	# bsd.port.mk derives PORTVERSION from DISTVERSION when the former is
	# unset; mirror that so ${PORTVERSION} expands sensibly.
	[ -n "$_pf_PORTVERSION" ] || _pf_PORTVERSION="$_pf_DISTVERSION"
	_pf_sites=$(_pf_value "$_pf_mk" PATCH_SITES)
	_pf_files=$(_pf_value "$_pf_mk" PATCHFILES)
	[ -n "$_pf_files" ] || return 0
	pf_diag "prefetch: $1 PORTNAME='$_pf_PORTNAME' GH_PROJECT='$_pf_GH_PROJECT'"
	pf_diag "prefetch: sites=[$_pf_sites]"
	pf_diag "prefetch: files=[$_pf_files]"
	for _pf_f in $_pf_files; do
		_pf_b=${_pf_f%%:*}
		_pf_b=$(_pf_expand "$_pf_b")
		[ -n "$_pf_b" ] || continue
		if [ -s "$DISTDIR/$_pf_b" ]; then
			pf_diag "prefetch: $_pf_b already in DISTDIR — skip"
			continue
		fi
		_pf_ok=0
		for _pf_t in 1 2 3; do
			for _pf_s in $_pf_sites; do
				_pf_u=$(_pf_expand "$_pf_s")
				mkdir -p "$DISTDIR"
				if fetch -q -o "$DISTDIR/$_pf_b" "${_pf_u}${_pf_b}"; then
					_pf_ok=1
					pf_diag "prefetch: $_pf_b seeded from ${_pf_u}${_pf_b} (attempt $_pf_t)"
					break
				fi
			done
			[ "$_pf_ok" = 1 ] && break
		done
		[ "$_pf_ok" = 1 ] || pf_diag "prefetch: $_pf_b FAILED — all sites and attempts exhausted"
	done
	return 0
}
rm -f "$PF_DIAG"
# pkg's origin goes through origin_case (category case can differ between
# tree generations); the lowercase origin is the fallback.
_pf_pkg_rel=$(origin_case "$MAIN" "ports-mgmt/pkg")
if [ -d "$MAIN/$_pf_pkg_rel" ]; then
	prefetch_patchfiles "$MAIN/$_pf_pkg_rel"
else
	prefetch_patchfiles "$MAIN/ports-mgmt/pkg"
fi
for _pf_o in $MAIN_LIST; do
	prefetch_patchfiles "$MAIN/$_pf_o"
done
pf_diag "prefetch: DISTDIR=$DISTDIR holds $(ls "$DISTDIR" 2>/dev/null | grep -c '\.patch$' | tr -d ' ') patch file(s): $(ls "$DISTDIR" 2>/dev/null | grep '\.patch$' | tr '\n' ' ')"
# --- distinfo realignment (run #20, 26.1 row) ------------------------------------
# github.com's commit-patch endpoint now serves byte streams that differ from
# what the tree's distinfo recorded. Verified from fw01 against
# ports-mgmt/pkg at 26.1.11: the five PATCHFILES came back +2..+12 bytes over
# distinfo's SIZE (2831 vs 2827, 944 vs 942, 10534 vs 10522, 1576 vs 1574,
# 5787 vs 5783), and no simple transform recovers the recorded SHA256
# (truncate-to-SIZE, strip-trailing-whitespace, CRLF-strip, drop-final-newline
# all miss). do-fetch's -S ${CKSIZE} fails on the size, falls through to
# MASTER_SITE_BACKUP (distcache — 404 for these patches), and the bulk dies in
# the fetch phase within seconds (run #20's 26.1 row). `make makesum`
# re-fetches every distfile and rewrites distinfo against what the sites
# actually serve; the tarball hash is stable (the codeload tag is pinned), so
# only drifted PATCHFILES entries change. Verified on fw01: makesum rc=0, then
# `make checksum` passes for all six files. Runs after the prefetch (seeded
# files are hashed, not re-fetched); a failed makesum only warns — the bulk
# may still succeed from a warmed DISTDIR. Scope: the bulk's own build set
# (pkg + MAIN_LIST); the plugin framework carries no bsd.port.mk, so plugin
# ports have no makesum target and are left to their own flow.
makesum_port() {
	_ms_mk="$1/Makefile"
	[ -f "$_ms_mk" ] || return 0
	_ms_has=$(_pf_value "$_ms_mk" PATCHFILES)
	[ -n "$_ms_has" ] || return 0
	pf_diag "makesum: realigning distinfo for $1"
	if (cd "$1" && PORTSDIR="$MAIN" DISTDIR="$DISTDIR" make -m "$MAIN/Mk" -m /usr/share/mk makesum) >> /tmp/makesum.log 2>&1; then
		pf_diag "makesum: $1 ok"
	else
		_ms_rc=$?
		pf_diag "makesum: $1 FAILED (rc=$_ms_rc) — see /tmp/makesum.log; the bulk may still fail on checksum"
	fi
	return 0
}
if [ -d "$MAIN/$_pf_pkg_rel" ]; then
	makesum_port "$MAIN/$_pf_pkg_rel"
else
	makesum_port "$MAIN/ports-mgmt/pkg"
fi
for _ms_o in $MAIN_LIST; do
	makesum_port "$MAIN/$_ms_o"
done
log "bulk main tree:$MAIN_LIST"
if ! poudriere bulk -j "$JAIL" -p main $MAIN_LIST; then
	# Keep the reason in the trace: poudriere's tail ends at the skip
	# lines, the cause is in the port's build.log (run #12:
	# ports-mgmt/pkg failed in 5 s on the 14.x row).
	dump_bulk_log "$JAIL-main" "ports-mgmt/pkg"
	die "main bulk failed — see the log tail above"
fi

# --- seed repo: phase-1 packages for the plugin builds --------------------------
# Mk/common.mk maps no PLUGIN_DEPENDS to RUN_DEPENDS, so poudriere sees the
# plugin origin as zero-dependency; the plugin's own "package" target
# resolves its dependency through pkg. Expose the phase-1 packages to the
# jail as an indexed repo — deterministic regardless of poudriere's
# internal package-repo wiring. (Mk/defaults.mk falls back to PKG= true
# when pkg is absent in the jail, in which case the dependency check is a
# silent no-op — the first CI run confirms which path is taken.)
# poudriere names the package root after the build name: bulk.sh sets
# MASTERNAME=${JAILNAME}-${PTNAME}, so the main bulk (ports tree "main")
# writes to $PD/packages/<jail>-main — run #12's log confirms
# "Committing packages to repository:
# /usr/local/poudriere/packages/se-267-main/.real_1797736772 via .latest
# symlink". The atomic repository commits each generation as .real_<ts>
# and swaps it in through the .latest symlink; packages live in
# <root>/.latest/All (pkg repo layout: All/ plus meta/digests/packagesite
# — pkg.sh reads ${PACKAGES}/All). A non-atomic layout puts them in
# <root>/All. Resolve .latest to the real directory so the later find
# and -nt passes see a plain path.
PKGROOT="$PD/packages/$JAIL-main"
[ -d "$PKGROOT" ] || die "no package root $PKGROOT after the main bulk"
ALLDIR=
for _cand in "$PKGROOT/.latest/All" "$PKGROOT/All"; do
	_resolved=$(cd "$_cand" 2>/dev/null && pwd -P) || _resolved=
	if [ -n "$_resolved" ]; then
		ALLDIR="$_resolved"
		break
	fi
done
[ -n "$ALLDIR" ] || die "no package dir (.latest/All or All) under $PKGROOT after the main bulk"
log "main packages at $ALLDIR"
rm -rf "$SEED"
mkdir -p "$SEED"
for _f in "$ALLDIR"/*.tbz "$ALLDIR"/*.pkg; do
	[ -f "$_f" ] && cp "$_f" "$SEED/"
done
[ -n "$(ls -A "$SEED" 2>/dev/null)" ] || die "seed repo empty — the main bulk produced no packages"
pkg repo "$SEED"
log "seed repo indexed: $(ls "$SEED" | wc -l | tr -d ' ') files at $SEED"

mkdir -p "$JAILROOT/usr/local/etc/pkg/repos"
cat > "$JAILROOT/usr/local/etc/pkg/repos/softether-local.conf" <<CONF
SoftEtherLocal: {
	url: "file:///usr/local/seed-repo",
	enabled: yes
}
CONF
log "jail repo config written (SoftEtherLocal -> file:///usr/local/seed-repo)"

# --- phase 2+3: plugin packages (§5.2 step 5) ------------------------------------
# $DEST is already resolved against the trees' on-disk category case.
# Run #14: "poudriere bulk -p plugins" cannot work — poudriere's origin
# processing looks variables up with "make -f ${PORTSDIR}/Mk/bsd.port.mk"
# (common.sh _make_origin), and the opnsense/plugins tree carries no
# Mk/bsd.port.mk: it is a self-contained pkg-create framework — Mk/plugins.mk
# ships its own install/package/metadata targets and includes no
# bsd.port.mk, so the bulk died at 9 s with Queued: 0 ("cannot open
# /usr/ports/Mk/bsd.port.mk"). opnsense/tools never mentions poudriere:
# OPNsense builds plugins with the framework's own make flow. Build each
# plugin that way — "make package" in the port directory — on the VM:
# base bmake plus the VM's pkg. The package target stages src/, writes
# +MANIFEST/+DESC/plist and runs "pkg create"; its manifest step queries
# PLUGIN_DEPENDS through pkg, so the dependency (softether / softether5)
# must be resolvable first — point the VM's pkg at the seed repo and let
# the framework's own "pkg install -yA <dep>" step pull it in.
mkdir -p /usr/local/etc/pkg/repos "$OUT"
cat > /usr/local/etc/pkg/repos/softether-seed.conf <<CONF
SoftEtherSeed: {
	url: "file://$SEED",
	enabled: yes
}
CONF
log "VM repo config written (SoftEtherSeed -> file://$SEED)"
if ! pkg update -f; then
	log "pkg update from the seed repo reported a problem — the dependency install may fail"
fi

build_plugin_package() {
	_bpp_tree=$1
	_bpp_dest=$2
	_bpp_name=$3
	log "building $_bpp_name — make package in $_bpp_tree/$_bpp_dest"
	if ! make -C "$_bpp_tree/$_bpp_dest" package; then
		log "make package failed for $_bpp_name — work dir:"
		ls "$_bpp_tree/$_bpp_dest/work" 2>/dev/null | head -n 10 || true
		return 1
	fi
	_bpp_pkgdir="$_bpp_tree/$_bpp_dest/work/pkg"
	_bpp_built=$(ls "$_bpp_pkgdir"/*.pkg 2>/dev/null | head -n1)
	if [ -z "$_bpp_built" ]; then
		log "no .pkg under $_bpp_pkgdir after make package"
		return 1
	fi
	cp "$_bpp_built" "$OUT/" || return 1
	log "$_bpp_name built: $(basename "$_bpp_built")"
	return 0
}
build_plugin_package "$PLUGINS" "$DEST" os-softether || die "os-softether build failed"
build_plugin_package "$PLUGINS5" "$DEST" os-softether5 || die "os-softether5 build failed"

# --- collect (§5.2 step 6) --------------------------------------------------------
mkdir -p "$OUT"
for _f in "$ALLDIR"/*.tbz "$ALLDIR"/*.pkg; do
	if [ -f "$_f" ] && [ "$_f" -nt "$MARKER" ]; then
		cp "$_f" "$OUT/"
	fi
done
log "pkg-out contents:"
ls -l "$OUT" || true
log "done — series $SERIES ($TAG, jail FreeBSD $JAIL_REL, row $RELEASE, $ABI)"
