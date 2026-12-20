#!/bin/sh
#
# bump-ports.sh — dynamic version bump for the SoftEther ports (spec §4.2).
#
# Runs INSIDE the FreeBSD VM, after the opnsense repos are checked out at the
# pinned point tag and before poudriere (§5.2 steps 1-2). It bumps DISTVERSION
# of security/softether (4.x RTM) or security/softether5 (5.x) in a synced
# opnsense/ports tree, then regenerates distinfo with "make makesum", which
# also fetches every tarball the port declares — for softether5 the six
# GH_TUPLE submodule tarballs (BLAKE2, tinydir, cpu_features, liboqs,
# oqs-provider, libhamcore) plus the metalefty PATCHFILES.
#
# Usage:
#   sh scripts/bump-ports.sh <ports-tree> <train> <target-version> [release-date]
#
#     <ports-tree>     root of the synced opnsense/ports checkout
#     <train>          "softether"  -> security/softether  (4.x RTM)
#                      "softether5" -> security/softether5 (5.x dev)
#     <target-version> upstream version, bare: "4.44-9807" or "5.2.5192"
#                      (a leading "v" and a trailing "-rtm" are stripped)
#     [release-date]   4.x only, "YYYY.MM.DD": softether-download.com embeds
#                      the release date in MASTER_SITES; rewrite it when the
#                      4.x train moves. Ignored for softether5.
#
# Behaviour:
#   * no-op (exit 0) when the tree is already at-or-ahead of the target —
#     idempotent, safe to run on every build;
#   * rewrites the first DISTVERSION= (PORTVERSION= fallback) assignment;
#   * for the 4.x train rewrites the "-rtm-<date>-tree" segment of
#     MASTER_SITES when [release-date] is given;
#   * runs "make makesum" so every declared tarball is fetched and checksummed
#     before poudriere compiles.
#
# Deliberate non-behaviours:
#   * GH_TUPLE submodule SHAs are NOT moved — refreshing them is the
#     maintainer step "make x-maintainer-tuples" in the port directory, so a
#     DISTVERSION bump cannot silently swap submodule pins;
#   * PORTEPOCH and PATCHFILES are left alone; a warning is logged when they
#     are present, since they are keyed to the current DISTVERSION and the CI
#     run is what proves they still apply.
#
# Invoke with "sh" (or "bash") rather than relying on the mode bit: files
# pushed through the GitHub contents API land without +x.
#
set -eu

die() { printf 'bump-ports: error: %s\n' "$*" >&2; exit 1; }

[ "$#" -ge 3 ] || die "usage: $0 <ports-tree> <train> <target-version> [release-date]"

PORTS_ROOT=$1
TRAIN=$2
TARGET=$3
RELEASE_DATE=${4:-}

case "$TRAIN" in
	softether)  PORT_SUBDIR=security/softether ;;
	softether5) PORT_SUBDIR=security/softether5 ;;
	*)          die "train must be 'softether' or 'softether5' (got '$TRAIN')" ;;
esac

MAKEFILE="$PORTS_ROOT/$PORT_SUBDIR/Makefile"
[ -f "$MAKEFILE" ] || die "no Makefile at $MAKEFILE — is $PORTS_ROOT a synced opnsense/ports tree?"

# Normalise the target: bare version, no "v" prefix, no "-rtm" suffix.
TARGET=$(printf '%s' "$TARGET" | sed -e 's/^v//' -e 's/-rtm$//')
[ -n "$TARGET" ] || die "empty target version"

# --- read the pinned version ---------------------------------------------------
# Tolerant of "KEY=<value>", "KEY=\t<value>" and "KEY = value" styles.
DISTVER=""
for KEY in DISTVERSION PORTVERSION; do
	DISTVER=$(sed -n "s/^${KEY}[[:space:]]*=[[:space:]]*//p" "$MAKEFILE" | head -n1)
	[ -n "$DISTVER" ] && break
done
[ -n "$DISTVER" ] || die "no DISTVERSION/PORTVERSION in $MAKEFILE"

printf 'bump-ports: %s/%s current=%s target=%s\n' "$TRAIN" "$PORT_SUBDIR" "$DISTVER" "$TARGET"

# --- compare (FreeBSD base ships GNU sort, so sort -V is safe) ----------------
if [ "$(printf '%s\n%s\n' "$DISTVER" "$TARGET" | sort -V | tail -n1)" != "$TARGET" ]; then
	printf 'bump-ports: %s already at-or-ahead of %s — nothing to do\n' "$DISTVER" "$TARGET"
	exit 0
fi

# --- rewrite the version line ---------------------------------------------------
# Emits the opnsense convention "KEY=<TAB>value" — the old form printed
# key TAB value with no "=" and bmake rejected the line ("Invalid line").
tmp="$MAKEFILE.tmp.$$"
awk -v key="$KEY" -v ver="$TARGET" '
	{
		eq = index($0, "=")
		if (!done && eq > 1) {
			prefix = substr($0, 1, eq - 1)
			sub(/[[:space:]]+$/, "", prefix)
			if (prefix == key) {
				print key "=\t" ver
				done = 1
				next
			}
		}
		print
	}
	END { if (!done) exit 1 }
' "$MAKEFILE" > "$tmp" || die "failed to rewrite $KEY in $MAKEFILE"
cat "$tmp" > "$MAKEFILE"
rm -f "$tmp"
printf 'bump-ports: %s %s: %s -> %s\n' "$TRAIN" "$PORT_SUBDIR" "$DISTVER" "$TARGET"

# --- 4.x train: MASTER_SITES embeds the release date ---------------------------
if [ "$TRAIN" = softether ] && [ -n "$RELEASE_DATE" ]; then
	tmp="$MAKEFILE.tmp.$$"
	sed "s|-rtm-[0-9.]*-tree|-rtm-${RELEASE_DATE}-tree|" "$MAKEFILE" > "$tmp"
	cat "$tmp" > "$MAKEFILE"
	rm -f "$tmp"
	printf 'bump-ports: %s MASTER_SITES release date -> %s\n' "$TRAIN" "$RELEASE_DATE"
fi

# --- warnings for version-keyed constructs ------------------------------------
if grep -q '^PATCHFILES=' "$MAKEFILE"; then
	printf 'bump-ports: note: %s carries PATCHFILES keyed to the old version — the CI run must confirm they still apply\n' "$TRAIN"
fi
if grep -q '^PORTEPOCH=' "$MAKEFILE"; then
	printf 'bump-ports: note: %s carries PORTEPOCH — review whether the epoch still fits the new version\n' "$TRAIN"
fi
if [ "$TRAIN" = softether5 ]; then
	printf 'bump-ports: note: GH_TUPLE submodule pins unchanged (refresh via "make x-maintainer-tuples" if needed)\n' "$TRAIN"
fi

# --- fetch + checksum -----------------------------------------------------------
# DISTDIR is honoured from the environment (build-in-vm.sh points it at a
# controlled path so distfiles survive between runs and stay prunable);
# the ports framework default otherwise.
printf 'bump-ports: make makesum in %s/%s\n' "$TRAIN" "$PORT_SUBDIR"
( cd "$PORTS_ROOT/$PORT_SUBDIR" && make makesum )
printf 'bump-ports: done\n'