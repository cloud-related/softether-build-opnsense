# SoftEther VPN Package Repository — Specification (`softether-build-opnsense`)

*Revision 9 — CI hardening after the first four failed runs: `actions/checkout@v7` (SHA-256 repo init fix, checkout#1843), publish-job `actions: read`, and the push-to-main trigger recorded (§3, §5.1, §5.3, §6); run #3 is the first live end-to-end attempt (2026-12-19). Decision history: §11.*

## 1. Overview & Objectives

Build a self-updating, zero-cost CI/CD pipeline hosted on GitHub that compiles, signs, and publishes FreeBSD/OPNsense packages for **SoftEther VPN** across multiple OPNsense release trains.

**Public-service posture:** the repository is public and the pipeline is free-tier only, so the package repo is a standing community service — any OPNsense user can consume it with a two-file drop (§7), no GitHub account required, and the published `gh-pages` site carries a status/setup page showing the last successful build per ABI.

### Primary Goals
1. **Multi-Version OPNsense Support:** Build ABI-compatible packages for `26.1.x`, `26.7.x`, and future `27.1.x` releases.
2. **Dual SoftEther Train Support:** Package both the **4.x RTM** (`softether`, e.g. `4.44-9807`) and the **5.x Stable/Developer** (`softether5`, e.g. `5.2.5192`) trains, alongside the OPNsense GUI wrapper plugin (`os-softether`).
3. **Upstream-Driven Rebuilds:** Automatically detect new commits or releases in upstream OPNsense and SoftEther repositories and trigger targeted rebuilds.
4. **GitHub Free-Tier Compliance:** Operate entirely within GitHub's free tier (public repository) using nested KVM FreeBSD VMs on Ubuntu runners and GitHub Pages for `pkg` repository hosting.
5. **Public-Service Delivery:** Zero-auth consumption, a human-readable status page on `gh-pages`, and documentation sufficient for a newcomer to add the repo in two minutes.

### Repository topology

One public repository ships the whole service:

| | |
| :--- | :--- |
| Repository | `softether-build-opnsense` (public) |
| Build side | default branch: workflows, ports patches, `versions.json`, `state.json`, scripts |
| Package side | `gh-pages` branch: the published `pkg` repo + status/setup page; doubles as the retention store (§9) |
| Targets | OPNsense `26.1.x` / `26.7.x` on `FreeBSD:14:amd64` and `FreeBSD:15:amd64` (§2) |
| Output | signed `pkg` repository at `https://cloud-related.github.io/softether-build-opnsense/<ABI>/latest` |
| Consumer | OPNsense client config (§7): two-file drop, no auth, no CLI |

The Linux/apt sibling (`softether-build-linux`, Debian Trixie first) is designed and deferred — §8.

### Build side vs. package side — one repo, not two

Splitting the *builder* (workflows, `state.json`, scripts) from the *package repository* (the served tree) into separate repos was considered and **deferred**:

* The `gh-pages` branch already **is** that split: `main` holds the build side, the force-pushed `gh-pages` tree holds the package side, and its history stays at one commit — the repo never bloats with package generations.
* The branch doubles as the **retention store** (§9): stamped generation directories (`latest` + `previous`) persist across deploys because the publish job assembles each new tree from the existing branch. A separate site repo — or artifact-only Pages deployment — would lose that persistence and need a second mechanism to keep the previous generation.
* Cost of splitting: a second repo, a cross-repo token for pushes (`GITHUB_TOKEN` is same-repo only), and two READMEs/status pages to keep in sync.
* No free-tier gain: public repos already consume zero included compute, and the per-repo 1 GB Pages / 10 GB cache budgets are already under budget.
* **Revisit if:** a second builder ever publishes into the same package repo (ARM builds, another distro, a community fork), or the package tree needs its own git history / a packages-only consumer-facing repo.

§2–§7 describe this repository; §8 records the deferred Linux/apt sibling; §9–§10 cover retention and free-tier accounting.

---

## 2. Target Build Matrix

Packages must be built against the exact FreeBSD major/minor base and OpenSSL version used by each OPNsense series:

| OPNsense Series | Target ABI | FreeBSD Base VM | OpenSSL Flavor | Status |
| :--- | :--- | :--- | :--- | :--- |
| **26.1.x** | `FreeBSD:14:amd64` | `14.3` | opnsense repo (`build.conf` `SSL?=`) | Active |
| **26.7.x** | `FreeBSD:15:amd64` | `15.1` | opnsense repo (`build.conf` `SSL?=`) | Active |
| **27.1.x** | `FreeBSD:15:amd64` | `15.2` | opnsense repo | Staged (enabled upon upstream tag) |

*Matrix configuration is externalized in `versions.json` so adding `27.1` or retiring `26.1` requires no workflow YAML edits.*

**Two versioning schemes — keep them apart.** OPNsense has its own version numbering: `26.1`, `26.7`, … are *trains* (also *series*), always two segments. Each train is built on a specific **FreeBSD release** (`14.3`, `15.1`, …), which appears in exactly three places: the base VM (`freebsd-vm`'s `release:` input), the train's `config/<version>/build.conf` (`OS?=`), and the pkg ABI triple (`FreeBSD:14:amd64` / `FreeBSD:15:amd64`). The `stable/26.7`-style branch names and `config/26.7/` directory names upstream are **OPNsense versions**, never FreeBSD releases.

**Resolved upstream mapping (2026-12-15, verified against the repos).** All three build-relevant opnsense repos carry matching **point-release tags** per series, and tags are immutable — so each series pins all three repos to one shared tag:

| Repo | 26.1 series | 26.7 series | Notes |
| :--- | :--- | :--- | :--- |
| `opnsense/tools` | tag `26.1.11` | tag `26.7.11` | Branch `master` only, carrying `config/<latest series>/`; every tag carries its own `config/<series>/build.conf` (26.1 → `OS?= 14.3`, 26.7 → `OS?= 15.1`; both pin `SSL?= ../opnsense/openssl` — OpenSSL comes from the opnsense repo, not ports) |
| `opnsense/ports` | tag `26.1.11` | tag `26.7.11` | No `stable/26.1.x` branches exist; `stable/26.7.7` exists but is historical naming — prefer the tags |
| `opnsense/plugins` | tag `26.1.11` | tag `26.7.11` | Point tags for both series; `stable/26.1` / `stable/26.7` branches also exist |
| `opnsense/core` | `stable/26.1` | `stable/26.7` | Two-segment branches (recorded for reference; the package build does not check out core directly) |

The latest point tag per series is what `check-upstream.yml` watches: a new tag (`26.7.12`, …) supersedes the pinned `tag` and triggers a rebuild of that series. `freebsd-src` has no `stable/26.7` branch — the base comes from the VM release + `build.conf` `OS?=`, not from a source branch. The `27.1` entry stays staged until its first point tag exists.

**`versions.json` entry shape:**

```json
{
  "version": "26.7",
  "abi": "FreeBSD:15:amd64",
  "freebsd_release": "15.1",
  "openssl": "3.5",
  "tag": "26.7.11",
  "status": "active"
}
```

> **Tag pinning is explicit.** Each entry names the shared point-release **tag** of `opnsense/tools`, `opnsense/ports` and `opnsense/plugins` for that series. A configured tag missing upstream fails the job loudly (not silently rebuilds the wrong tree). Retiring a series = flipping `status` to `retired`; adding `27.1` = appending an entry.

---

## 3. Upstream Repositories & Change Detection

### Monitored Upstreams
1. **SoftEther 4.x RTM:** `https://github.com/SoftEtherVPN/SoftEtherVPN_Stable` (default-branch HEAD; release tags are stale)
2. **SoftEther 5.x Train:** `https://github.com/SoftEtherVPN/SoftEtherVPN` (default-branch HEAD; release tags are stale)
3. **OPNsense point releases:** `opnsense/tools`, `opnsense/ports`, `opnsense/plugins` — watched through the shared point-release tag pinned in `versions.json` (§2); a new point tag for a series (`26.7.12`, …) supersedes the pin.
4. **OPNsense GUI plugin:** `mimugmail/plugins` — the fork that preserves `security/softether` after its removal from `opnsense/plugins` (2025-08-29, §4.1); watched on its `security/softether` path. The fork carries no `stable/26.x` branches — the plugin directory is series-agnostic and is overlaid onto each series' pinned plugins tree.

The two SoftEther repos are watched on their **default-branch HEADs**: both trains' release tags are stale (`v4.41-9787-rtm`, 2025-05; `5.2.5192`, 2026-11), so the HEADs are the change signal.

### Polling Mechanism (`check-upstream.yml`)
* **Schedule:** Runs via `cron` every 6 hours (`0 */6 * * *`) + manual `workflow_dispatch`.
* **State Tracking:** Compares current upstream commit SHAs / latest release tags against `state.json` in the repository root.
* **Selective Rebuild Logic:**
  * If a **SoftEther** upstream HEAD changes → rebuild `softether` and `softether5` across all active OPNsense versions.
  * If a **new point tag** appears for a series (`26.1.12`, `26.7.12`, …) → rebuild all packages for that specific series.
  * If `mimugmail/plugins`' `security/softether` changes → rebuild both plugin variants for all active series.
  * Commits updated `state.json` and dispatches `build-packages.yml` with the affected matrix targets.
* **Concurrency:** `build-packages.yml` uses a per-ABI `concurrency` group (`concurrency: build-${{ matrix.abi }}`, `cancel-in-progress: false`) so overlapping dispatches queue instead of racing on the same package tree.

### Build-input trigger (push to `main`)
`build-packages.yml` also fires on `push` to `main` touching a build input — `scripts/**`, the workflow itself, or `versions.json` — so a pushed CI fix rebuilds without anyone pressing anything, and no Actions token has to leave the editing side. `state.json` is deliberately **not** a path: the poller's own commit must not double-fire next to the dispatch it sends. *(Implemented 2026-12-19, commit `3af1bc1`; recorded here in Revision 9.)*

---

## 4. Packaging & Port Customization Requirements

### 4.1 Coexistence of 4.x (`softether`) and 5.x (`softether5`)
* Both ports install binaries to identical paths (`/usr/local/bin/vpnserver`, `vpncmd`, etc.) and declare `CONFLICTS_INSTALL` with each other. Both `.pkg` archives can coexist in the same `pkg` repository so the user selects which train to install via `pkg install softether` or `pkg install softether5`.
* **Plugin provenance (resolved 2026-12-15):** upstream `opnsense/plugins` **removed** `security/softether` on 2025-08-29 (commit `8fc13983`, "security/softether: remove development plugin"; cherry-picked into `stable/25.7`); it is absent from both pinned tags (`26.1.11`, `26.7.11` — verified against the `security/` listings at both tags). The preserved source is the maintainer's fork **`mimugmail/plugins`** (maintainer `m.muenz@gmail.com`), confirmed by the owner as maintained and built by mimugmail for the community (his `mimugmail/opn-repo` is the bug-tracker/build side; the fork itself has no `stable/26.x` branches and no workflows — the plugin directory is series-agnostic). The preserved Makefile (`PLUGIN_VERSION= 0.1`, `PLUGIN_DEVEL= yes`) hardcodes **`PLUGIN_DEPENDS= softether`** — the 4.x train, *not* `softether5` as earlier revisions assumed (the 2018 original and the last upstream version 0.3 agree). Its layout (`src/etc` + `src/opnsense`) matches 26.x-era plugins (verified against `security/tinc` at tag `26.7.11`).
* **Overlay strategy:** the build tree takes the framework (`Mk/`, other plugins) from the series' pinned `opnsense/plugins` tag and **overlays** `security/softether` from `mimugmail/plugins` into it (§5.2 step 1). The fork alone is 20.7-era framework and must not be used as the build tree.
* **Plugin variants (mapping inverted by the corrected default):** build two plugin packages from the same preserved source:
  1. `os-softether` — **unpatched**, depends on `softether` (4.x): matches the preserved source and mimugmail's distribution.
  2. `os-softether5` — patched `PLUGIN_DEPENDS= softether5` and `PLUGIN_CONFLICTS= softether` (written **bare** — `Mk/plugins.mk` appends the `-devel` form and prefixes every entry with `os-` itself; the Revision 7 wording `os-softether` would double-prefix), sharing `/usr/local/etc/rc.d/softether` and GUI MVC files (renamed from `os-softether-stable`: with the 4.x default unpatched, "stable" no longer distinguishes the variants; the names now mirror the port names).
  * This allows OPNsense's plugin manager (`System -> Firmware -> Plugins`) to cleanly track dependencies without `pkg` solver conflicts.
  * **Build note (resolved in Revision 8):** the two variants share one plugin origin, so they cannot both come from one poudriere bulk run. Chosen mechanism: **two null-mounted plugins trees** — `plugins` (pinned tag + overlay) and a scratch copy `plugins5` carrying the `os-softether5` patch — one `poudriere bulk` run each; `pkg create` post-processing was rejected (it would bypass the framework's own packaging). Four framework facts drive this, all read from `Mk/plugins.mk`, `Mk/defaults.mk` and `Mk/common.mk` at tag `26.7.11`:
    1. `PLUGIN_PREFIX?= os-` — the package name is `os-<PLUGIN_NAME>`; there is no separate origin rename, the rename **is** the `PLUGIN_NAME` patch (`softether` → `softether5`), applied to `plugins5` only.
    2. `PLUGIN_DEVEL= yes` in the 26.x framework yields `os-softether-devel` (tier 4, `-devel` suffix). The 20.7-era preserved source predates that logic and mimugmail distributes the plain `os-softether`, so the overlay **normalises `PLUGIN_DEVEL` to empty** — a third, deliberate patch applied to both trees (grep-guarded: a no-op if the fork ever drops the variable).
    3. `PLUGIN_CONFLICTS` entries are written **bare** (`softether`): the framework appends the `-devel` form and prefixes every entry with `os-` itself.
    4. `Mk/common.mk` maps no `PLUGIN_DEPENDS` to `RUN_DEPENDS` — poudriere sees the plugin origin as zero-dependency, so the plugin's own `package` target (`pkg install -yA <dep>`) resolves its dependency through a **seed repo**: the phase-1 packages, indexed with `pkg repo`, exposed to the jail via a `pkg/repos` config. Without it the dependency step would silently no-op (`Mk/defaults.mk` falls back to `PKG= true` when pkg is absent in the jail).
    `scripts/build-in-vm.sh` implements all of this; the first CI run verifies it end to end.

### 4.2 Dynamic Port Version Bumping
* Because `opnsense/ports` frequently lags behind upstream SoftEther releases, a pre-build script (`scripts/bump-ports.sh`) will:
  1. Check if the upstream SoftEther tag (e.g., `5.2.5192` or `4.44-9807-rtm`) is newer than `PORTVERSION`/`DISTVERSION` in `opnsense/ports`.
  2. Update `DISTVERSION` in the port `Makefile`, fetch the upstream source tarball (including submodules if required by `softether5` such as bundled `cpu_features` or `liboqs`), and run `make makesum` inside the FreeBSD VM before compiling.

### 4.3 Bundled Runtime Dependencies
* Any non-base runtime dependency built during compilation (specifically `devel/cpu_features` if not present in OPNsense's official package mirror for that ABI) must be exported alongside `softether*.pkg` into the custom `pkg` repository so `pkg install` resolves offline/single-repo installs cleanly.
* With poudriere as the build engine (§5.2), dependency packages land in the poudriere package cache automatically; the publish step copies every produced package for the ABI, not a hand-maintained list.

---

## 5. Build Pipeline Architecture (`build-packages.yml`)

### 5.1 Runner & VM Environment
* **Host Runner:** `ubuntu-latest` (KVM hardware acceleration enabled — GitHub-hosted Linux runners expose `/dev/kvm`).
* **Action pinning:** `vmactions/freebsd-vm` is pinned to **`v1.6.1`** (verified 2026-12-15; inputs confirmed: `release`, `mem`, `envs`, `prepare`, `run`, two-way workspace sync with `copyback: true` by default). Note: v1.6.1 defaults to **FreeBSD 15.2 when `release:` is omitted** — always set `release:` explicitly from `versions.json`. Bump the pin deliberately.
* **Checkout pinning:** every `actions/checkout` is pinned to **`@v7`**. This repo stores **SHA-256 objects** (new-repo default); `actions/checkout@v4` inits the workspace as SHA-1 and dies on this with `couldn't find remote ref <sha>` + git exit 128 (checkout issue #1843, still open — fix PR #1945 unmerged). **v6.0.3 fixed init** (PR #2439, 2026-06-02), so @v7 is the floor. Every other git consumer must speak SHA-256 too: the publish job inits its local `gh-pages` repo with `--object-format=sha256`, and the plugin-fork overlay is a **clone+copy** (a `git fetch` across hash algorithms is fatal).
* **Host Disk Reclamation:** Purge pre-installed SDKs (`/usr/share/dotnet`, `/usr/local/lib/android`, `/opt/ghc`, unused Docker images) prior to VM boot. Target ≥ 28 GB free; since `ubuntu-latest` offers only ~30 GB after the standard purge, add a **fail-fast disk guard** (`df` check after boot, warn/fail under threshold) rather than trusting the purge alone.
* **Nested FreeBSD VM:** `vmactions/freebsd-vm`
  * `release`: Mapped from `versions.json` (`14.3` or `15.1`; the action matches the newest available release, easing the 15.1→15.2 move for 27.1)
  * `mem`: `6144` (6 GB RAM — the action's default; raise to `8192` if the OpenSSL/softether5 builds prove tight)
  * `cache-after-prepare: true` (caches the prepared VM image — bootstrap packages installed by `prepare`). Use `cache-after-prepare-key-suffix` to invalidate it deliberately (e.g. after a FreeBSD-release bump) instead of waiting for LRU eviction.
  * `data-dir` / `cache-dir`: point at a controlled path so VM images and caches stay observable and prunable.

### 5.2 Build Steps Inside FreeBSD VM

> The `opnsense/tools` targets `make ports-*` / `make plugins-*` do not exist. `opnsense/ports` is a plain FreeBSD ports tree and `opnsense/plugins` is a separate repo; the realistic engine is **poudriere** (two ports trees), with plain per-port `make package` as fallback.

1. **Sync trees.** Clone/checkout `opnsense/tools`, `opnsense/ports`, `opnsense/plugins` at the series' shared point-release **tag** from `versions.json` (one tag, three repos — §2). The tools checkout supplies `config/<series>/build.conf` with the train's `OS?=` (FreeBSD release) and pinned dependency versions; `make update VERSION=` is not needed for package-only builds. Then overlay the plugin: fetch `mimugmail/plugins` and check out its `security/softether` directory into the plugins tree (§4.1 provenance) — the fork supplies the plugin, the tag supplies the framework.
2. **Version bumps.** Apply `scripts/bump-ports.sh` and the `os-softether5` plugin patch (§4.1).
3. **Poudriere setup.** Create (or restore from the cached image) a poudriere jail whose `OSRELEASE` matches the VM's FreeBSD release, with **three** null-mounted ports trees: the synced `opnsense/ports` (main), the synced `opnsense/plugins` (plugins, overlay applied) and a scratch copy `plugins5` carrying the patched variant (§4.1 build note).
4. **Compile port packages** (skipping base and kernel builds):
   ```sh
   poudriere bulk -j "${JAIL}" -p main \
     security/softether security/softether5 devel/cpu_features
   ```
   Poudriere pulls declared dependencies (OpenSSL, etc.) automatically and reuses already-built dependency packages from its package cache, so repeated upstream-only rebuilds stay cheap.
5. **Compile plugin packages** from the plugins tree:
   ```sh
   poudriere bulk -j "${JAIL}" -p plugins  security/softether   # → os-softether
   poudriere bulk -j "${JAIL}" -p plugins5 security/softether   # → os-softether5
   ```
   The second bulk runs against `plugins5` — a scratch null-mounted copy carrying the patched variant (§4.1 build note). Before it, the phase-1 packages are indexed as a **seed repo** inside the jail so the plugin framework's dependency step resolves (`pkg install -yA softether` / `softether5`).
   *Fallback if poudriere proves awkward for the plugin tree:* build each plugin with its own `make package` inside the plugin directory under the OPNsense build framework — verify the exact invocation during implementation.
6. **Collect** built `.pkg` files (poudriere package dirs for both trees + plugins output), run `pkg repo` over them, and write the result to `pkg-out/` in the workspace root — the action's two-way sync copies it back to the host runner for artifact upload.

**Build-time budget:** a cold run (OpenSSL + cpu_features + both SoftEther trains) is realistically **45–90+ minutes per matrix job**; with the prepared-image cache and poudriere dependency reuse, expect **~20–40 minutes**. Size the free-tier plan and the 6-hour poller accordingly — rebuild waves are the cost, polling is nearly free.

### 5.3 Repository Signing & Publishing
* **Artifact Handoff:** Matrix jobs upload `pkg-out/` (the workspace-root directory §5.2 step 6 writes and the VM sync copies back) as short-lived workflow artifacts (`retention-days: 1`).
* **Repo Generation (`publish` job):**
  * Job permissions: `contents: write`, `pages: write` (the force-push to `gh-pages`) **and `actions: read`** — a job-level `permissions` block *replaces* the workflow-level one, so the artifact download would fail without it.
  * **`pkg` tooling:** GitHub's Ubuntu runners do **not** ship `pkg`. Either `apt-get install pkg` on the host or run the `pkg repo` step inside a FreeBSD VM. Do not assume it is present.
  * Downloads all ABI folders into a single tree (`FreeBSD:14:amd64/latest/`, `FreeBSD:15:amd64/latest/`).
  * Generates `meta.conf` and `packagesite.pkg` via `pkg repo` signed with an RSA private key stored in GitHub Actions Secret `PKG_SIGNING_KEY`.
  * Force-pushes the static repository tree (plus an `index.html` status/setup page, a `repo.pub` public key, and **`.nojekyll`** so Jekyll processing does not mangle or hide the tree) to the `gh-pages` branch.
  * **Retention (§9):** snapshots the current generation as `previous/` in the same tree and prunes anything older than the last two successful builds before the force-push.

---

## 6. Operational Constraints & Mitigations (Gotchas)

| Constraint / Risk | Impact | Mitigation |
| :--- | :--- | :--- |
| **Public vs. Private Repo Quota** | Private repos are capped at 2,000 Linux mins/mo and 500 MB artifact storage. | Host as a **public repository** (unlimited standard Linux minutes) and keep intermediate artifact retention at `1 day`. Note the flip side: if this ever goes private, 2,000 min/mo ≈ barely one full rebuild wave per day. |
| **GitHub 10 GB Cache Eviction** | Caching multiple full FreeBSD QCOW2 images + `/usr/obj` can exceed 10 GB and trigger eviction. | Clean `/usr/obj` and `/usr/ports/distfiles` inside the VM before `vmactions` saves the cache; keep cache footprint under ~3 GB per FreeBSD major version. Use `cache-after-prepare-key-suffix` for deliberate invalidation. |
| **60-Day Cron Auto-Pause** | GitHub disables scheduled workflows on repos with zero commits for 60 days. | Committing `state.json` on upstream updates resets the timer; add a monthly no-op timestamp commit if no upstream updates occur within 45 days. |
| **OpenSSL 3.5+ Compatibility (26.7+)** | OPNsense 26.7 upgrades to OpenSSL 3.5, which deprecates legacy OpenSSL 1.1 APIs used in older 4.x SoftEther builds. | Configure `security/softether` (4.x) port with `USES=ssl` and patch any deprecated OpenSSL 3.5 EVP/ENGINE flags if upstream 4.x RTM lags behind OpenSSL 3.5. |
| **OPNsense Local Bridge / Port Conflicts** | Default SoftEther port 443 conflicts with OPNsense WebGUI; FreeBSD `if_bridge` loops if bridged to an active IP interface. | Document in repo `README.md`: disable port 443 listener (use TCP 5555) and assign a dedicated physical NIC to SoftEther's local bridge. |
| **Nested-VM build time** | Cold builds can exceed 90 min per matrix job; naive 6-hourly full rebuilds would dominate the minute budget. | Polling is SHA-diff only (no builds); rebuilds fire only on real upstream changes; poudriere reuses dependency packages; per-ABI concurrency queues rather than stacks runs. |
| **`pkg` missing on Ubuntu runners** | The publish step cannot run `pkg repo` out of the box. | `apt-get install pkg` on the host, or run signing inside a FreeBSD VM (see §5.3). |
| **Floating action tag** | `freebsd-vm@v1`-style refs can move or not exist; v1.6.1 defaults to FreeBSD 15.2 when `release:` is omitted. | Pin `vmactions/freebsd-vm@v1.6.1`; always set `release:` from `versions.json`; bump deliberately. |
| **SHA-256 object store** | The repo stores SHA-256 objects; a SHA-1 client dies on it — `couldn't find remote ref` in `checkout@v4`, `mismatched algorithms: client sha1; server sha256` in a cross-algorithm fetch. | Pin `actions/checkout@v7` (v6.0.3+ fixes init); `git init --object-format=sha256` for any local repo talking to it; clone+copy instead of fetch across algorithms. |
| **Tag/series drift** | A series' pinned point tag can go missing (retired train) or a new point tag can land upstream. | A missing tag fails the job loudly; a new point tag supersedes the pin via `check-upstream.yml`; retiring a series is a `versions.json` edit, never a YAML edit. |
| **Plugin removed upstream** | `security/softether` is absent from the pinned `opnsense/plugins` tags — a tag-only checkout loses the GUI wrapper. | Overlay the preserved directory from `mimugmail/plugins` onto the pinned plugins tree (§4.1, §5.2 step 1); watch the fork for changes (§3). |
| **Pages 1 GB site limit vs. two-generation retention** | A force-pushed static tree holding two full package generations grows toward the per-site limit. | Packages are small (~5–20 MB each); prune to exactly two generations (§9) and have the publish job log the resulting site size. |

---

## 7. Client Configuration on OPNsense
End-user setup on the firewall requires dropping two files:
1. **Public Key:** `/usr/local/etc/ssl/certs/softether-repo.pub`
2. **Repo Definition:** `/usr/local/etc/pkg/repos/SoftEther.conf`
   ```ucl
   SoftEther: {
     url: "https://cloud-related.github.io/softether-build-opnsense/${ABI}/latest",
     signature_type: "PUBKEY",
     pubkey: "/usr/local/etc/ssl/certs/softether-repo.pub",
     enabled: yes,
     priority: 10
   }
   ```

---

## 8. Deferred: the Linux/apt Sibling Repository (`softether-build-linux`)

Deferred by the owner (2026-12-15) while the OPNsense side is implemented first. Its design is settled and recorded here so it survives intact:

* **Target:** Debian Trixie (13) first, externalized in `linux-targets.json` — `{"targets": [{"distro": "debian", "codename": "trixie"}]}` — so adding a future Debian release, or a Fedora entry later, is a data edit, not a workflow or repo-name edit (the repo name is distro-agnostic on purpose).
* **Packages:** `softether` (4.x RTM) and `softether5` (5.x) built from **upstream source** (CMake on both trains — no ports lag, no bump-script equivalent). No plugin dimension: the `vpnserver`/`vpncmd` binaries plus a **systemd unit** instead of `os-softether`; config under `/etc/softether`, state under `/var/db/softether`.
* **Build & publish:** `ubuntu-latest` with a plain `debian:trixie` container (docker) — no nested VM, no QCOW2 images; minimal in-repo `debian/` packaging; `Packages.gz` + `Release`/`InRelease` signed with a GPG key in the repo's own secret (`APT_SIGNING_KEY`), public keyring published alongside; the same artifact-handoff → single publish job → force-push `gh-pages` pattern as §5.3, with the §9 retention applied to the apt pool (previous generation's `.deb`s kept for rollback/re-download).
* **Change detection:** its own copy of `check-upstream.yml` polling the same two SoftEther upstreams against its own `state.json`; dispatches target only the codenames listed in `linux-targets.json`.
* **Client setup:** keyring under `/etc/apt/keyrings/`, then `deb [signed-by=/etc/apt/keyrings/softether-repo.gpg] https://cloud-related.github.io/softether-build-linux/ trixie main`, then `apt update && apt install softether5` (or `softether`).
* **Open items when it resumes:** enumerate the real build deps for both trains and determine whether a trixie `cpu_features` equivalent exists or must be vendored; choose `dpkg-deb --build` (staged root) vs `fpm` for `.deb` wrapping; seed files including `linux-targets.json`.

---

## 9. Retention: Last Two Successful Builds

**Policy:** the `gh-pages` tree always holds the **two most recent successful build generations** — `latest` (current) plus one previous generation — and nothing older.

* **Why:** cheap insurance against a regression in a new upstream tag (e.g. a SoftEther 5.x release that builds clean but misbehaves at runtime); users can pin the previous generation while a fix lands, and the maintainer can roll back without a rebuild.
* **Mechanism:** the publish job copies the current `latest/` tree to `previous/` before writing the new generation; consumers pin it via a second repo definition pointing at `.../previous` (or an explicit URL) — `latest` remains the default for everyone.
* **Cost:** two generations ≈ tens of MB — comfortably inside the 1 GB Pages site; the publish job prunes anything older before the force-push and logs the resulting site size.
* **Note:** retention lives in the *tree*, not in git history — `gh-pages` is force-pushed, so the previous generation survives only as long as the prune step keeps it.

---

## 10. Free-Tier Accounting: per account vs. per repo

| Allowance (Free plan) | Counted per… | Effect on this design |
| :--- | :--- | :--- |
| Actions compute (2,000 min/mo) | **Account (user or org), pooled across repos**; billed to the repo owner | Irrelevant while the repo is public — standard Linux runners in public repos consume zero included compute. Only matters if the repo ever goes private (then 2,000 min/mo ≈ barely one rebuild wave per day). |
| Artifact + Packages storage (500 MB) | Account (pooled) | Trivial with `retention-days: 1`. |
| Actions cache (10 GB) | **Per repository** | The QCOW2/`/usr/obj` cache discipline (§5.1, §6) applies here; keep the footprint under ~3 GB per FreeBSD major version. |
| Pages site (1 GB) | **Per repository/site** | One site for this repo; two generations (§9) fit with margin — packages are ~5–20 MB each. |
| 60-day cron auto-pause | **Per repository** (default-branch commits) | `state.json` commits reset this repo's timer; the monthly no-op commit applies per repo. |

Net: while the repo is public, the free tier is effectively unbounded for this design — zero included compute, and two generations of small packages sit well inside the per-repo Pages and cache budgets. The deferred Linux sibling (§8) would draw on its own per-repo budgets when it resumes.

---

## 11. Changes log

### Revision 9 (2026-12-19) — CI hardening after the first four failed runs
1. **Root cause of all four failed runs (build-packages #1–#2, check-upstream #1–#2):** `actions/checkout@v4` inits the workspace as SHA-1; this repo stores SHA-256 objects, so the fetch dies `couldn't find remote ref <sha>` + git exit 128 (checkout#1843; fix PR #1945 unmerged). **Fix:** `actions/checkout@v7` everywhere — v6.0.3 shipped "Fix checkout init for SHA-256 repositories" (PR #2439, 2026-06-02) — commits `c7545c0` (build-packages) + `50c3d04` (check-upstream). Run #3 on `c7545c0` is the first live end-to-end attempt.
2. **§3:** the push-to-main trigger on build inputs (`scripts/**`, the workflow, `versions.json`; `state.json` excluded) recorded — implemented at `3af1bc1`, self-driven CI iteration with no Actions token on the editing side.
3. **§5.1:** checkout pinning recorded (@v7 floor, SHA-256 rationale); the fork-overlay clone+copy rule restated for the same reason.
4. **§5.3:** publish-job permissions gain `actions: read` — the job-level block replaces the workflow-level one, so `download-artifact` would fail without it.
5. **§6:** new gotcha row — SHA-256 object store.

### Revision 8 (2026-12-19) — plugin-variant build mechanism recorded; `build-in-vm.sh` seeded
1. **§4.1 build note resolved:** two null-mounted plugins trees (`plugins` = pinned tag + overlay, and a scratch copy `plugins5` carrying the patched variant), one `poudriere bulk` run each; `pkg create` post-processing rejected (it would bypass the framework's own packaging). Framework facts recorded, all read from `Mk/plugins.mk` / `Mk/defaults.mk` / `Mk/common.mk` at tag `26.7.11`: `PLUGIN_PREFIX?= os-` (the rename **is** the `PLUGIN_NAME` patch); `PLUGIN_DEVEL= yes` → `os-softether-devel` in the 26.x framework (hence the overlay normalises `PLUGIN_DEVEL` to empty — a deliberate third patch, grep-guarded); bare `PLUGIN_CONFLICTS` entries; no `PLUGIN_DEPENDS→RUN_DEPENDS` mapping (hence the in-jail **seed repo** — phase-1 packages indexed with `pkg repo` — for the plugin's dependency step).
2. **§4.1 variant bullet corrected:** `PLUGIN_CONFLICTS= softether` (bare), not `os-softether` — the framework prefixes `os-` itself.
3. **§5.2 steps 3 & 5 updated** for the third tree and the seed-repo step; the `make package` fallback note stays.
4. **§12:** the "exact plugin build invocation" item is resolved; new first-CI-run verification items added (jail pkg availability vs the `PKG= true` fallback, origin-case handling, stale jail package-DB versions, `Mk/devel.mk` interaction).
5. **Seed:** `scripts/build-in-vm.sh` pushed (task slice 3) — one script per matrix row implementing §5.2 steps 1–6: tool guards (`pkg`/`git`/`poudriere`), jail with release cross-check, tag checkouts, `build.conf` `OS?=` guard, fork overlay with case-resolved paths, `PLUGIN_DEVEL` normalisation, `plugins5` patch (name/depends + bare conflicts), version bumps with `DISTDIR`, seed repo, three bulks, marker-filtered collect into `pkg-out/`.

### Revision 7 (2026-12-15) — plugin provenance resolved; §4.1 premise corrected
1. **Upstream removal verified:** `opnsense/plugins` removed `security/softether` on 2025-08-29 (commit `8fc13983`, "security/softether: remove development plugin", cherry-picked into `stable/25.7`); absent from tags `26.1.11` and `26.7.11` (verified against the `security/` listings at both tags).
2. **Preserved source confirmed:** `mimugmail/plugins` (fork; maintainer `m.muenz@gmail.com`; `PLUGIN_VERSION= 0.1`, `PLUGIN_DEVEL= yes`) carries `security/softether`; owner confirms mimugmail maintains/builds it (his `mimugmail/opn-repo` is the bug-tracker/build side; the fork itself has no `stable/26.x` branches and no workflows — the plugin directory is series-agnostic).
3. **§4.1 premise corrected:** the preserved Makefile hardcodes `PLUGIN_DEPENDS= softether` (4.x), not `softether5` — matching the 2018 original and the last upstream version (0.3, in `verifw/plugins`). Variant mapping inverted and renamed: `os-softether` = unpatched 4.x variant (matches source and mimugmail's distribution); `os-softether5` = patched 5.x variant (renamed from `os-softether-stable`).
4. **Overlay strategy recorded (§4.1, §5.2 step 1):** framework from the series' pinned plugins tag; plugin directory overlaid from the fork. Layout compatibility verified — `security/tinc` at 26.7.11 uses the same `src/etc` + `src/opnsense` layout.
5. **§3:** `mimugmail/plugins` added as a monitored upstream; selective-rebuild bullet added for plugin changes.
6. **§6:** new gotcha row — plugin removed upstream.
7. **§12:** plugin open items updated (26.x-framework build verification, `PLUGIN_DEVEL` support, `os-softether` name collision with mimugmail's repo).

### Revision 6 (2026-12-15) — upstream mapping resolved; seed files drafted
1. **Ref-pinning model resolved (verified against all three opnsense repos):** `opnsense/tools`, `opnsense/ports` and `opnsense/plugins` all carry matching **point-release tags** per series (`26.1.11`, `26.7.11`); each series pins all three to one shared tag (§2). `opnsense/core` recorded on its `stable/26.x` branches. `freebsd-src` has no `stable/26.7` — base comes from the VM release + `build.conf` `OS?=`, not from a source branch.
2. **§2 rewritten:** two-versioning-schemes note (OPNsense trains vs FreeBSD releases); mapping table with verified refs; `versions.json` entry shape now carries a single `tag` field instead of three `*_branch` fields; OpenSSL corrected to come from the opnsense repo (`build.conf` `SSL?=`), not ports.
3. **§3 rewritten:** SoftEther repos watched on default-branch HEADs (release tags stale); opnsense repos watched via the pinned point tag; selective-rebuild bullets updated.
4. **§5.1:** action pinned to `vmactions/freebsd-vm@v1.6.1` with verified inputs; `release:` always pinned (v1.6.1 defaults to 15.2 when omitted).
5. **§5.2:** step 1 rewritten for tag checkout; step 6 rewritten for the workspace `pkg-out/` + two-way-sync handoff.
6. **§6:** floating-tag and branch-drift rows updated for the tag model.
7. **§12 closed items** marked; **seed files drafted and pushed** alongside this revision (workflows, `versions.json`, `state.json`, `scripts/bump-ports.sh`, `scripts/build-in-vm.sh`, `README.md`, `index.html`, `.nojekyll`).

### Revision 5 (2026-12-15) — organisation confirmed
1. **Repository located and confirmed:** `cloud-related/softether-build-opnsense` (public, created 2026-12-15; `doc/spec.md` committed there at Revision 4). The §12 open item "confirm the GitHub account/org name" is closed.
2. **URL placeholders resolved:** all `<github-user>` occurrences replaced with `cloud-related` — published URLs are org Pages (`https://cloud-related.github.io/softether-build-opnsense/...`); the deferred sibling resolves to `https://cloud-related.github.io/softether-build-linux/`.

### Revision 4 (2026-12-15) — single-repo scope, finalised for the repository
1. **Scope reduced per owner:** the specification now covers `softether-build-opnsense` only (OPNsense/FreeBSD first); the two-repo framing is removed from §1 (topology table → single-repo description) and §10 is reframed for this repo.
2. **§8 condensed to a deferral note:** the Debian Trixie mini-spec keeps its settled design (repo name, `linux-targets.json`, container build, apt signing, systemd unit, own poller, client config) plus its two open items, recorded for when the sibling is picked up.
3. **Finalised for the repo:** revision markers cleaned from the body, §7 hardcodes the repo name (`softether-build-opnsense`), open items re-scoped to this repo.

### Revision 3 (2026-12-15)
1. **Two-repo topology:** §1 now defines `softether-build-opnsense` (FreeBSD/OPNsense) and `softether-build-linux` (Debian Trixie), with shared conventions and independent per-repo budgets.
2. **New §8:** full mini-spec for the Debian repo — container builds, upstream-source packaging, apt signing, systemd unit, its own `check-upstream` copy.
3. **New §9:** retention policy — last two successful builds (`latest` + `previous`), per-tree mechanism, cost note; wired into the §5.3 publish step.
4. **New §10:** free-tier accounting table (per-account vs. per-repo allowances).
5. **§6:** new gotcha row — Pages 1 GB site limit vs. two-generation retention.
6. **§1 decision note:** the build side and the package side stay in one repo per ecosystem — the `gh-pages` branch already provides the split and doubles as the retention store; revisit triggers recorded.
7. **Repo names confirmed by owner:** `softether-build-opnsense` (FreeBSD/OPNsense) and `softether-build-linux` (Debian Trixie as first target; codenames externalized in `linux-targets.json`).
8. **Targets file renamed by owner:** `debian-targets.json` → `linux-targets.json`, with a distro-generic shape (`{"targets": [{"distro": "debian", "codename": "trixie"}]}`) — a later Fedora (or any other Linux) entry is a data edit; the repo name `softether-build-linux` is already distro-agnostic, so nothing else needs renaming.

### Revision 2 (feasibility review)
1. **§5.2 rewritten:** replaced invented `make ports-*` / `make plugins-*` tools targets with a two-tree poudriere design; added build-time budget.
2. **§2 / §3:** `versions.json` carries explicit `tools_branch` / `ports_branch` / `plugins_branch` per train; check-upstream fails loudly on missing branches.
3. **§5.1 / §6:** concrete action-tag pinning; disk guard; `data-dir`/`cache-dir` control; `cache-after-prepare-key-suffix` invalidation.
4. **§5.3:** publish job gains `contents: write` + `pages: write`; `pkg` tooling availability; `.nojekyll`.
5. **§5 / §3:** per-ABI `concurrency` group so overlapping dispatches queue.
6. **§1 / §6:** public-service framing; gotchas for build time, `pkg` availability, tag pinning, branch drift.
7. **§4.1 / §4.3:** two-plugin-variant build note; dependency export = everything poudriere produced.

---

## 12. Open Items / Implementation Verifications

* ~~Confirm the current concrete `v1.x.y` tag of `vmactions/freebsd-vm`~~ — **done:** `v1.6.1` (§5.1); re-confirm at each deliberate bump.
* ~~Confirm the `26.1` / `26.7` branches exist in `opnsense/tools`, `opnsense/ports`, `opnsense/plugins`~~ — **done:** resolved to shared point-release tags `26.1.11` / `26.7.11` (§2); core recorded on `stable/26.1` / `stable/26.7`.
* ~~Seed files~~ — **done:** `versions.json`, `state.json`, `scripts/bump-ports.sh` pushed in the Revision 6 commit (`fa1cb7c`); `scripts/build-in-vm.sh` pushed in the Revision 8 commit (task slice 3).
* ~~Confirm the exact plugin build invocation (poudriere plugins tree vs per-plugin `make package`) and record the choice in §4.1.~~ — **done (Rev 8):** two null-mounted trees (`plugins` + patched `plugins5`) + the in-jail seed repo, recorded in the §4.1 build note; `scripts/build-in-vm.sh` implements it; the first CI run validates end to end.
* First-CI-run verifications for the plugin build (all designed around in `build-in-vm.sh`): whether pkg exists inside the poudriere jail — if not, `Mk/defaults.mk`'s `PKG= true` fallback makes the dependency check a silent no-op (the package still builds; the seed repo then matters only for manifest correctness); whether poudriere normalises lowercase bulk origins against capitalised category directories (the script resolves the on-disk case itself via `origin_case`/`ls-tree`, so this is belt-and-braces); stale versions in the jail's persistent package DB across cached runs (cosmetic: manifest annotation only); whether `Mk/devel.mk` interferes with the normalised empty `PLUGIN_DEVEL`.
* Verify the preserved plugin (v0.1, `PLUGIN_DEVEL= yes`, 20.7-era source) builds under the 26.x plugin framework — layout matches (verified), but `PLUGIN_DEVEL` handling and the framework's `Mk/` expectations need a real build.
* Decide how the `os-softether` name/version collides with mimugmail's community repo (same package name, `PLUGIN_VERSION= 0.1`): rely on repo priority (§7 sets `priority: 10`), or bump the local version (e.g. `0.1_1`/`0.2`) so this repo wins or ties cleanly.
* Confirm the role of `make update VERSION=` in `opnsense/tools` for single-port builds (§5.2). **Seed status:** not used — package-only builds; keep it that way unless CI shows otherwise.
* Generate the signing keypair; export `repo.pub` (pkg); store the private key as `PKG_SIGNING_KEY` in the repo's Actions secrets (the apt-side `APT_SIGNING_KEY` belongs to the deferred sibling, §8). *(UI one-off for the owner.)*
* Decide the AI-maintenance automation loop (bot-branch vs PR flow) and set a `daily_cap` on the fix-CI trigger.