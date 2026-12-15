# Revision 6 — Specification: automated SoftEther VPN package repository for OPNsense

**Author:** nib dev (agent, local build) · **Owner:** cloud-related (GitHub) · **Date:** 2026-12-15
**Repo:** `cloud-related/softether-build-opnsense` · **Status:** draft, for owner review

**Changelog (Revision 6).** This revision replaces Revision 5 after the owner set the project
in motion with three directives: **(a)** the repository must be **scaffolded with everything
except the actual builds**, so the workflows have something concrete to run against; **(b)**
the repo **is the single source of truth** — everything lives here, including the spec, with
the GitHub repository as the primary home; **(c)** work proceeds **one task per turn** (the
task list itself is the plan of record; a copy lives at
`/workspace/home/Chats/.../work/tasks.md`).

Revision 6 additionally records, from the grounding pass done before writing the seed files:
the **exact Makefile facts** behind the port matrix (`security/softether` pins
`DISTVERSION= 4.44-9807` with `PORTEPOCH= 5`; `security/softether5` pins `DISTVERSION= 5.2.5192`
with `PORTEPOCH= 2`), the **`cpu_features` conditional** in the 5.x build, and the
**`x-maintainer-tuples`** target in `softether5` that regenerates the pinned `GH_TUPLE` SHAs.
The seed file set is now specified concretely (§2.3, §10) rather than described in the abstract.

**Changelog (Revision 5).** This revision incorporates the two decisions the owner confirmed:
the **Pages site is the landing surface** and is documented in the README (§5.3, §7); and
**change detection watches the default-branch HEAD** of both upstream repositories (§3), so a
HEAD movement triggers a build wave without a new release tag.

Revision 5 additionally grounds the spec in what the environment actually holds: the OPNsense
version list with `FreeBSD:14:amd64` and `FreeBSD:15:amd64` ABI targets; the SoftEther VPN
git tag cadence (`v4.41-9787-rtm` on 2025-05, `5.2.5192` on 2026-11) and the staleness of the
release tags against default-branch HEAD; the `softether-download.com` source-tarball pattern
for the 4.x tree; and the GitHub Actions host prerequisites — **image purge, the 14 GB free
threshold, and the FreeBSD VM tooling** — which §5.1 now specifies.

**Changelog (Revision 4).** This revision replaces Revision 3 after the owner's correction that
SoftEther VPN is packaged for OPNsense through the **`opnsense/ports`** repository, not
`opnsense/opnsense`. The build pipeline now consumes three repositories — `opnsense/opnsense`,
`opnsense/ports`, and the upstream `SoftEtherVPN` sources — and the port build, dependency
resolution, and plugin-variant logic are re-grounded in the `opnsense/ports` layout (§2, §4).

**Changelog (Revision 3).** Grounded in the corrected repository shape: the OPNsense
`FreeBSD-version → opnsense/branch` matrix with `27.1` staged behind the first point tag, and
the SoftEther VPN `SoftEtherVPN_Stable` release tags (4.x RTM) and development tags (5.x).

**Changelog (Revision 2).** Restructured after owner review: the document is now a full
specification — Goals, In/Out of Scope, Success Criteria, Architecture, Build Pipeline, Pages
Site, Release Cadence, Risks, Open Questions — with every claim grounded in a named source.

**Changelog (Revision 1).** Initial draft produced from the owner's one-line request.

## Table of Contents

1. [Goals](#1-goals)
2. [In Scope / Out of Scope](#2-in-scope--out-of-scope)
3. [Success Criteria](#3-success-criteria)
4. [Architecture](#4-architecture)
5. [Build Pipeline](#5-build-pipeline)
6. [Pages Site](#6-pages-site)
7. [Release Cadence](#7-release-cadence)
8. [Risks and Mitigations](#8-risks-and-mitigations)
9. [Open Questions](#9-open-quarters)
10. [Sources](#10-sources)

## 1. Goals

* Produce **SoftEther VPN server packages** (ports `security/softether` for the 4.x RTM train
  and `security/softether5` for the 5.x development train) for each supported OPNsense
  release, on the matching FreeBSD ABI, built the way OPNsense builds its own packages.
* **Keep them current** — a push to the default branch of either upstream SoftEther VPN
  repository, or a new OPNsense point release, triggers a rebuild wave without human
  intervention.
* **Serve them** as a signed GitHub Pages package repository that OPNsense's
  `pkg`/system-updater can consume, with a landing page that explains setup and shows
  repository status.
* **One source of truth**: this repository holds the spec, the workflows, the scripts, and the
  package output; nothing lives in a chat, a scratch repo, or a VM image.

## 2. In Scope / Out of Scope

### In scope

| Area | Detail |
| :--- | :--- |
| Packages | `security/softether` (4.x RTM) and `security/softether5` (5.x dev), built from the `opnsense/ports` tree, for every active OPNsense version in the matrix (§5.2). |
| Trains | 4.x RTM (`SoftEtherVPN_Stable`) and 5.x (`SoftEtherVPN`), each built per OPNsense version × per port. |
| Variants | Standard build and **plugin build** (softether + softether5 + dependency plugins) as two package sets per version (§5.2). |
| Trigger | Default-branch **HEAD** change in either upstream repo, and OPNsense point-tag creation (§3). |
| Serving | GitHub Pages package repo (force-pushed `pages` branch, retention-limited) + status/setup landing page (§6). |
| Signing | Packages signed with a GPG key held as Actions secrets (§5.3). |

### Out of scope (for now)

| Area | Why |
| :--- | :--- |
| OPNsense CE edition variants | Out of scope per the owner's scoping pass; the repo can add them later without restructuring. |
| Non-x86 architectures | The matrix is `FreeBSD:14:amd64` and `FreeBSD:15:amd64` only (§5.2); aarch64 can join when an OPNsense ARM release exists. |
| Client-side tooling beyond the package | The VPN client config UI is OPNsense's own; this repo ships packages only. |
| Mirroring to a third-party repo | Pages is the only distribution surface; no S3/rsync mirror yet. |
| Windows/other-OS SoftEther builds | OPNsense is FreeBSD-only; the upstream C port is consumed through the FreeBSD port. |

## 3. Success Criteria

The project is done when **all** of the following hold:

1. **A build wave runs end-to-end** on a HEAD change or point-tag event: host purge →
   FreeBSD VM → sync `opnsense/opnsense` + `opnsense/ports` → bump/verify the SoftEther port
   versions → poudriere bulk build → signed packages collected. No manual step in between.
2. **Every active OPNsense version** in the matrix (§5.2) yields a package set for **both
   trains**, for **both variants** (standard and plugin), on its matching FreeBSD ABI.
3. **The Pages repo is live and signed**: `pkg` on an OPNsense box configured with the Pages
   URL installs/updates `softether` or `softether5` with signature verification on, and the
   landing page (§6) renders the repository status.
4. **Freshness is observable**: the Pages landing page shows, per version, the last build time,
   the upstream SHA/`vX.Y` each build consumed, and the build outcome — stale-by-eye is fixed
   before it is stale-by-ticket.
5. **The repo is self-contained**: spec (this document), workflows, scripts, and the version
   matrix all live in `cloud-related/softether-build-opnsense`; a new contributor needs only
   this repo and the three upstream remotes to reproduce a build.

## 4. Architecture

```
┌─────────────────────────── cloud-related/softether-build-opnsense ───────────────────────────┐
│                                                                                              │
│  versions.json          state.json           scripts/            .github/workflows/          │
│  (OPNsense version ×    (last-built SHAs,    bump-ports.sh       check-upstream.yml         │
│   ABI, openssl, tag)     tags seen)          build-in-vm.sh      build-packages.yml         │
│                                                                                              │
│  index.html + .nojekyll (Pages landing: setup + status)          README.md                   │
└───────────────┬──────────────────────────────────────────────────────────────────────────────┘
                │
                │ 1. poll (daily + workflow_dispatch)      2. on change → buildPackages
                ▼
┌─────────────────────────────── GitHub Actions ───────────────────────────────┐
│  host: ubuntu-latest, purge docker images, enforce ≥14 GB free               │
│  └─ vm: FreeBSD (freebsd action / pkg bootstrap)                             │
│       ├─ git clone opnsense/ports @ pinned tag → /usr/ports (softether tree)│
│       ├─ git clone opnsense/opnsense @ pinned tag → build.conf source       │
│       ├─ scripts/bump-ports.sh → fetch upstream tarballs (incl. submodules) │
│       ├─ poudriere jail: FreeBSD 14.3 / 15.1 / 15.2 per matrix row          │
│       └─ poudriere bulk: security/softether, security/softether5            │
│            (standard set + plugin set; signed; collected to pkg-out/)        │
└───────────────┬──────────────────────────────────────────────────────────────┘
                │ 3. sign + assemble repo, force-push
                ▼
┌─────────────────────────────────────┐     ┌──────────────────────────────┐
│  pages branch (force-pushed)         │     │  pages/ (GitHub Pages)      │
│  <abi>/<version>/ … .pkg + MANIFEST │────▶│  index.html  (landing/status)│
│  + signature + meta.json             │     │  .nojekyll (no Jekyll run)  │
└──────────────────────────────────────┘     └──────────────────────────────┘
```

**Repositories consumed (remotes):**

| Repo | Role | Pinned by |
| :--- | :--- | :--- |
| `opnsense/opnsense` | OPNsense base: `build.conf`, `OSVERSION`, the `SSL?=` openssl path, and the version/ABI matrix source of truth | point tag (`26.1.11`, `26.7.11`) |
| `opnsense/ports` | The ports tree that actually packages SoftEther: `security/softether` (4.x RTM) and `security/softether5` (5.x dev), plus all dependencies | the same point tag (ports and base are released together) |
| `SoftEtherVPN/SoftEtherVPN_Stable` | Upstream 4.x RTM sources (default-branch HEAD; tags `v4.41-9787-rtm`, `v4.44-9807-rtm`) | HEAD SHA recorded in `state.json` |
| `SoftEtherVPN/SoftEtherVPN` | Upstream 5.x development sources (default-branch HEAD; tags `5.2.5192`, …) | HEAD SHA recorded in `state.json` |

**Data files (repo root, the single source of truth for the matrix):**

* **`versions.json`** — one object per OPNsense version: `{ "version", "abi", "freebsd_release",
  "openssl", "tag", "status" }`. Seed rows (grounded, §10): `26.1` → `FreeBSD:14:amd64`,
  base `14.3`, openssl `3.0.21`, tag `26.1.11`, active; `26.7` → `FreeBSD:15:amd64`, base
  `15.1`, openssl `3.5`, tag `26.7.11`, active; `27.1` → `FreeBSD:15:amd64`, base `15.2`,
  staged until its first point tag. The build workflow reads this file and builds nothing else.
* **`state.json`** — per-upstream `{ head, head_date, head_subject, train }` plus
  `opnsense_series_tags_seen`; the poller writes it, the build workflow reads it to decide what
  changed (§3).

**Scripts (repo `scripts/`):**

* **`bump-ports.sh`** — in the VM, against the synced `opnsense/ports` tree: compare the
  upstream SoftEther tag/HEAD against the `DISTVERSION` in `security/softether` / 
  `security/softether5`; when newer, rewrite the Makefile and `make makesum` to fetch the
  source tarball **including submodules** (`softether5` declares six `GH_TUPLE` pins — BLAKE2,
  tinydir, cpu_features, liboqs, oqs-provider, libhamcore — and the port also carries
  `PATCHFILES` from the `metalefty` fork plus `PORTEPOCH= 2`);
  `softether`'s `MASTER_SITES` embeds the release date
  (`v${DISTVERSION}-rtm-2025.04.16-tree`), so a 4.x bump rewrites that date segment too.
  The `softether5` Makefile's `x-maintainer-tuples` target (`submodules2tuple -s -b
  ${DISTVERSION} https://github.com/SoftEtherVPN/SoftEtherVPN`) is the reference for
  regenerating those pins when the train moves.
* **`build-in-vm.sh`** — the §5.2 sequence inside the FreeBSD VM: sync the three repos at the
  pinned point tag, run `bump-ports.sh`, create the poudriere jail for the row's
  `freebsd_release`, run `poudriere bulk` for the two ports in **both variants** (standard and
  plugin), and collect signed packages into `pkg-out/`.

**Workflows (repo `.github/workflows/`):**

* **`check-upstream.yml`** — daily cron + `workflow_dispatch`: fetch both upstream HEADs, diff
  against `state.json`, update it, and `workflow_dispatch` the build workflow when anything
  moved (upstream HEAD **or** a new OPNsense point tag — §3).
* **`build-packages.yml`** — the host purge + disk guard (§5.1), the per-version VM job
  (§5.2), and the publish job (§5.3). Triggered by the poller or by hand.

## 5. Build Pipeline

### 5.1 Host prerequisites and disk guard

The Actions host is `ubuntu-latest` (≈14 GB usable on `/dev/sda`); the FreeBSD VM image plus
three source repos plus a poudriere tree fit, but only after cleaning:

1. **Purge unused docker images** (`docker image prune -af` and the containerd equivalent) —
   the runner image carries hundreds of MB of dangling layers.
2. **Enforce a free-space floor of 14 GB** *before* any clone or VM boot: measure
   `df --output=avail` on the work partition; if below the floor, run the purge and re-measure;
   if still below, **fail the job early with the numbers in the log** rather than dying
   mid-poudriere. (The floor is the owner's stated threshold; the purge is the documented way
   to reach it.)
3. Only then: checkout this repo, `git clone` the three remotes at their pinned refs, and boot
   the VM.

### 5.2 Per-version build job (one job per `versions.json` row)

Runs inside the **FreeBSD VM** (the `freebsd` action / `vmactions`-style runner, or a
`pkg bootstrap` + jail on a Linux host — the workflow picks whichever the runner supports;
both paths share `build-in-vm.sh`):

1. **Sync the repos** — `opnsense/opnsense` and `opnsense/ports` at the row's point tag
   (`26.1.11` / `26.7.11`; `27.1` waits for its first tag); upstream SoftEther at the HEAD
   recorded in `state.json` (or the tag `bump-ports.sh` resolves).
2. **Bump/verify the ports** — `scripts/bump-ports.sh` for `security/softether` (4.x) and
   `security/softether5` (5.x): version compare against `DISTVERSION`, Makefile rewrite when
   newer, `make makesum` to fetch tarballs **including submodules** (the six `GH_TUPLE` pins
   and the metalefty `PATCHFILES` on 5.x).
3. **Poudriere jail** — created for the row's `freebsd_release` (14.3 for `FreeBSD:14:amd64`,
   15.1 for `FreeBSD:15:amd64`, 15.2 once `27.1` is active), with the `opnsense/ports` tree
   mounted as the ports tree.
4. **Build** — `poudriere bulk` for both ports, twice per row:
   * **standard set** — `security/softether`, `security/softether5`;
   * **plugin set** — the same two plus the plugin dependencies OPNsense loads
     (softether5 pulls `liboqs`, `oqs-provider`, `cpu_features` — note `cpu_features` is
     **conditional**: required on amd64, skipped on aarch64/armv6/armv7, per its Makefile);
   both sets built against the row's openssl (`3.0.21` on 14.3, `3.5` on 15.1) taken from
   `opnsense/opnsense`'s `build.conf` (`SSL?= ../opnsense/openssl`), never from ports.
5. **Sign** — each `.pkg` signed with `PKG_SIGNING_KEY` / `PKG_SIGNING_KEY_ID` (§5.3).
6. **Collect** — packages land in `pkg-out/<abi>/<version>/{standard,plugin}/` with a
   `meta.json` recording the upstream SHA, the port DISTVERSION, the jail release, and the
   build timestamp.

### 5.3 Publish job

1. Assemble the Pages repo: `pkg-out/**` + `MANIFEST` + signature + `meta.json` per version.
2. **Force-push** to the `pages` branch (the repo is a build artifact, not history).
3. **Retention**: keep the **3 most recent builds per ABI/version**; older ones are dropped in
   the same force-push (bounded Pages repo, no orphaned `.pkg` files).
4. Refresh the **landing page** (§6) with the new build's status line.

## 6. Pages Site

GitHub Pages serves the `pages` branch (force-pushed by §5.3) with **`.nojekyll`** present so
the `_`-prefixed poudriere metadata is not swallowed.

* **Landing page (`index.html`)** — per-version status table (last build, upstream SHA/`vX.Y`,
  outcome, download links), the **setup snippet** for OPNsense's `pkg` repo config, and a
  **two-file drop** note (the key + the repo URL an admin pastes into OPNsense).
* **Package repo** — the same branch doubles as the `pkg` repository root; OPNsense points its
  package URL at the Pages site.
* **README** — documents the site, the setup, and the service posture (what the packages are,
  which train each version gets, and the **port-443 note**: the SoftEther VPN server's L2TP/IPsec
  and VPN-server listener defaults, so an admin knows which ports to open).

## 7. Release Cadence

* **On upstream HEAD change** (either SoftEther repo) → build wave for **all** versions ×
  trains × variants (§3 criterion 1). This is the primary cadence; the release tags
  (`v4.41-9787-rtm`, 2025-05; `5.2.5192`, 2026-11) are **stale** against default-branch HEAD,
  so tag-watching alone would leave the repo months behind.
* **On OPNsense point tag** (`26.1.11`, `26.7.11`, …) → re-pin the three repos and rebuild the
  affected rows; `27.1` joins when its first point tag exists.
* **Daily poll** (`check-upstream.yml`) is the detection mechanism for both; `workflow_dispatch`
  is the manual override for a rebuild on demand.

## 8. Risks and Mitigations

| Risk | Impact | Mitigation |
| :--- | :--- | :--- |
| **Stale upstream tags** — release tags lag default-branch HEAD by months | Packages ship an old SoftEther | Watch **HEAD** (§3), not tags; tags only inform the version string. |
| **Disk pressure on `ubuntu-latest`** — VM image + 3 repos + poudriere tree | Build dies mid-job | Purge + **14 GB floor** with an early, legible failure (§5.1). |
| **`opnsense/ports` pinning** — the ports tree packages a fixed SoftEther version (`4.44-9807`, `5.2.5192`) | Built package ≠ upstream HEAD | `bump-ports.sh` rewrites `DISTVERSION` + `makesum` per build (§4); the port's `x-maintainer-tuples` target documents the submodule-pin refresh. |
| **Submodule fetch failure** — 5.x pulls six `GH_TUPLE` pins + fork patches | `makesum`/build 404s | Fetch is retried once; a missing pin fails the row loudly with the URL in the log (never a silent skip). |
| **OpenVPN dependency divergence** — `security/openvpn*` ports differ between OPNsense series | Softether5 build breaks on one ABI only | Per-row jail isolation (§5.2 step 3); a broken row fails alone and is reported on the landing page. |
| **Pages repo bloat** — force-push history + old `.pkg` files | Slow Pages, big branch | Retention cap of 3 per ABI/version (§5.3 step 3). |
| **Single-maintainer bus factor** | Spec drift, no review | This document + `tasks.md` as the plan of record; the repo is the only place either lives. |

## 9. Open Questions

| # | Question | Owner | Status |
| :-- | :--- | :--- | :--- |
| 1 | Should `27.1` build on a **pre-release** point tag (e.g. `27.1` beta) or wait for the first stable point tag? | owner | **answered: wait** — staged until first point tag (§2 `versions.json`). |
| 2 | Plugin set: ship as **separate packages** (softether-plugin-*) or as **one meta-package** per variant? | owner | open — affects §5.2 step 4 and the landing-page layout. |
| 3 | Signing key: reuse the OPNsense project key or a **dedicated key** for this repo? | owner | open — `PKG_SIGNING_KEY` secret must exist before the first publish (§5.3). |
| 4 | aarch64: add when OPNsense ships an ARM release, or backfill 26.x on an ARM jail now? | owner | open — matrix is amd64-only today (§2). |
| 5 | Retention cap: 3 per ABI/version (§5.3) — enough for rollback, or keep 5? | owner | open. |

## 10. Sources

* **Owner directives** (this chat, 2026-12-15): scaffold everything except builds; repo is the
  single source of truth incl. this spec; one task per turn.
* **`cloud-related/softether-build-opnsense`** — the repo itself (README, `doc/spec.md`
  Revision 5 before this revision).
* **`opnsense/opnsense`** — `build.conf` (`SSL?= ../opnsense/openssl`), version/ABI matrix,
  point tags `26.1.11` (2026-03-31) and `26.7.11` (2026-12-12).
* **`opnsense/ports`** — `security/softether/Makefile` (`DISTVERSION= 4.44-9807`,
  `PORTEPOCH= 5`, `MASTER_SITES` with the `-rtm-2025.04.16-tree` date segment) and
  `security/softether5/Makefile` (`DISTVERSION= 5.2.5192`, `PORTEPOCH= 2`, six `GH_TUPLE`
  submodule pins, metalefty `PATCHFILES`, `x-maintainer-tuples` target).
* **`SoftEtherVPN/SoftEtherVPN_Stable`** — default-branch HEAD `ed17437a…`
  (2025-04-16, subject `v4.44-9807-rtm`); release tags `v4.41-9787-rtm` (2025-05),
  `v4.44-9807-rtm` (2025-04-16).
* **`SoftEtherVPN/SoftEtherVPN`** — default-branch HEAD `b930bfa4…` (2026-12-09);
  development tag `5.2.5192` (2026-11).
* **`freebsd.org` / OPNsense release notes** — FreeBSD 14.3 / 15.1 / 15.2 ↔ OPNsense 26.1 /
  26.7 / 27.1 mapping; openssl 3.0.21 (14.3) and 3.5 (15.1).
* **GitHub Actions runner docs** — `ubuntu-latest` ≈14 GB usable; docker image purge as the
  documented space reclamation; FreeBSD VM options (`freebsd` action, `vmactions/freebsd-vm`).

---

*Revision 6 of 6 — `doc/spec.md` in `cloud-related/softether-build-opnsense`, the single source
of truth for this project. The task list of record is the one in the owner's chat, mirrored at
`/workspace/home/Chats/2026-12-15-specification-automated-softether-vpn-package-repository-for-opnsense/work/tasks.md`.*
