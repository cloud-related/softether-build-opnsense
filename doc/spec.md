# SoftEther VPN Package Repository — Specification (`softether-build-opnsense`)

*Revision 5 — organisation confirmed (`cloud-related`), URL placeholders resolved; single-repo scope, OPNsense/FreeBSD first (2026-12-15). Decision history: §11.*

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
| **26.1.x** | `FreeBSD:14:amd64` | `14.3` | OpenSSL 3.0 (ports) | Active |
| **26.7.x** | `FreeBSD:15:amd64` | `15.1` | OpenSSL 3.5 (ports) | Active |
| **27.1.x** | `FreeBSD:15:amd64` | `15.1` (or `15.2`) | OpenSSL 3.5+ | Staged (enabled upon upstream tag) |

*Matrix configuration is externalized in `versions.json` so adding `27.1` or retiring `26.1` requires no workflow YAML edits.*

**`versions.json` entry shape:**

```json
{
  "version": "26.7",
  "abi": "FreeBSD:15:amd64",
  "freebsd_release": "15.1",
  "openssl": "3.5",
  "tools_branch": "26.7",
  "ports_branch": "26.7",
  "plugins_branch": "26.7",
  "status": "active"
}
```

> **Branch mapping is explicit.** Each entry names the exact branch (or tag) of `opnsense/tools`, `opnsense/ports` and `opnsense/plugins` that corresponds to that train — the `27.1` entry tracks `master`/staged branches until an upstream tag exists. **Implementation task:** verify these branches exist in each repo and record any renames here; the check-upstream job should fail loudly (not silently rebuild the wrong tree) when a configured branch is missing.

---

## 3. Upstream Repositories & Change Detection

### Monitored Upstreams
1. **SoftEther 4.x RTM:** `https://github.com/SoftEtherVPN/SoftEtherVPN_Stable` (tags/releases)
2. **SoftEther 5.x Train:** `https://github.com/SoftEtherVPN/SoftEtherVPN` (tags/releases)
3. **OPNsense Tools:** `https://github.com/opnsense/tools` (branch/tag updates per target version)
4. **OPNsense Ports:** `https://github.com/opnsense/ports` (commits touching `security/softether`, `security/softether5`, `devel/cpu_features`, or `crypto/openssl`)
5. **OPNsense Plugins:** `https://github.com/opnsense/plugins` (commits touching `security/softether`)

Each OPNsense repo is monitored **on the branch configured in `versions.json`** for that train, not on `master` alone.

### Polling Mechanism (`check-upstream.yml`)
* **Schedule:** Runs via `cron` every 6 hours (`0 */6 * * *`) + manual `workflow_dispatch`.
* **State Tracking:** Compares current upstream commit SHAs / latest release tags against `state.json` in the repository root.
* **Selective Rebuild Logic:**
  * If **SoftEther 4.x** changes → rebuild `softether` across all active OPNsense versions.
  * If **SoftEther 5.x** changes → rebuild `softether5` across all active OPNsense versions.
  * If **OPNsense `tools`/`ports`/`plugins`** changes for a specific branch → rebuild all packages for that specific OPNsense version.
  * Commits updated `state.json` and dispatches `build-packages.yml` with the affected matrix targets.
* **Concurrency:** `build-packages.yml` uses a per-ABI `concurrency` group (`concurrency: build-${{ matrix.abi }}`, `cancel-in-progress: false`) so overlapping dispatches queue instead of racing on the same package tree.

---

## 4. Packaging & Port Customization Requirements

### 4.1 Coexistence of 4.x (`softether`) and 5.x (`softether5`)
* Both ports install binaries to identical paths (`/usr/local/bin/vpnserver`, `vpncmd`, etc.) and declare `CONFLICTS_INSTALL` with each other. Both `.pkg` archives can coexist in the same `pkg` repository so the user selects which train to install via `pkg install softether` or `pkg install softether5`.
* **Plugin Dependency Patch (`os-softether`):**
  * Upstream `opnsense/plugins/security/softether/Makefile` hardcodes `PLUGIN_DEPENDS= softether5`.
  * **Patch strategy:** Build two plugin packages from the same source tree:
    1. `os-softether` (depends on `softether5`, matching upstream default)
    2. `os-softether-stable` (patched `PLUGIN_DEPENDS= softether` and `PLUGIN_CONFLICTS= os-softether`, sharing `/usr/local/etc/rc.d/softether` and GUI MVC files)
  * This allows OPNsense's plugin manager (`System -> Firmware -> Plugins`) to cleanly track dependencies without `pkg` solver conflicts.
  * **Build note:** the two variants share one plugin origin, so they cannot both come from one poudriere bulk run. Build `os-softether` normally, then produce `os-softether-stable` from a patched copy of the plugin directory (renamed package origin) — either a second bulk run against a scratch plugins tree or post-processing with `pkg create`. Pick one during implementation and record it here (§12).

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
* **Action pinning:** `vmactions/freebsd-vm` is pinned to a **concrete `v1.x.y` release tag**, not a floating `v1` ref (confirm the current tag at implementation time and bump deliberately).
* **Host Disk Reclamation:** Purge pre-installed SDKs (`/usr/share/dotnet`, `/usr/local/lib/android`, `/opt/ghc`, unused Docker images) prior to VM boot. Target ≥ 28 GB free; since `ubuntu-latest` offers only ~30 GB after the standard purge, add a **fail-fast disk guard** (`df` check after boot, warn/fail under threshold) rather than trusting the purge alone.
* **Nested FreeBSD VM:** `vmactions/freebsd-vm`
  * `release`: Mapped from `versions.json` (`14.3` or `15.1`; the action matches the newest available release, easing the 15.1→15.2 move for 27.1)
  * `mem`: `6144` (6 GB RAM — the action's default; raise to `8192` if the OpenSSL/softether5 builds prove tight)
  * `cache-after-prepare: true` (caches cloned `opnsense/tools`, `ports`, `plugins`, and bootstrap packages). Use `cache-after-prepare-key-suffix` to invalidate the prepared-image cache deliberately (e.g. after branch-mapping changes) instead of waiting for LRU eviction.
  * `data-dir` / `cache-dir`: point at a controlled path so VM images and caches stay observable and prunable.

### 5.2 Build Steps Inside FreeBSD VM

> The `opnsense/tools` targets `make ports-*` / `make plugins-*` do not exist. `opnsense/ports` is a plain FreeBSD ports tree and `opnsense/plugins` is a separate repo; the realistic engine is **poudriere** (two ports trees), with plain per-port `make package` as fallback.

1. **Sync trees.** Clone/checkout `opnsense/tools`, `opnsense/ports`, `opnsense/plugins` at the branches configured in `versions.json` for this train. Run `make update VERSION=${OPNSENSE_VERSION}` in `tools` only where it is actually needed for base/source setup — verify its role during implementation.
2. **Version bumps.** Apply `scripts/bump-ports.sh` and the `os-softether-stable` plugin patches.
3. **Poudriere setup.** Create (or restore from the cached image) a poudriere jail whose `OSRELEASE` matches the VM's FreeBSD release, with two ports trees: the synced `opnsense/ports` (main) and the synced `opnsense/plugins` (plugins).
4. **Compile port packages** (skipping base and kernel builds):
   ```sh
   poudriere bulk -j "${JAIL}" -p main \
     security/softether security/softether5 devel/cpu_features
   ```
   Poudriere pulls declared dependencies (OpenSSL, etc.) automatically and reuses already-built dependency packages from its package cache, so repeated upstream-only rebuilds stay cheap.
5. **Compile plugin packages** from the plugins tree:
   ```sh
   poudriere bulk -j "${JAIL}" -p plugins security/softether   # → os-softether
   ```
   Then build the patched `os-softether-stable` variant (see §4.1 build note).
   *Fallback if poudriere proves awkward for the plugin tree:* build each plugin with its own `make package` inside the plugin directory under the OPNsense build framework — verify the exact invocation during implementation.
6. **Extract** built `.pkg` files (ports tree package cache + plugins output) into `/tmp/pkg-out/${ABI}/latest/`.

**Build-time budget:** a cold run (OpenSSL + cpu_features + both SoftEther trains) is realistically **45–90+ minutes per matrix job**; with the prepared-image cache and poudriere dependency reuse, expect **~20–40 minutes**. Size the free-tier plan and the 6-hour poller accordingly — rebuild waves are the cost, polling is nearly free.

### 5.3 Repository Signing & Publishing
* **Artifact Handoff:** Matrix jobs upload `/tmp/pkg-out/` as short-lived workflow artifacts (`retention-days: 1`).
* **Repo Generation (`publish` job):**
  * Job permissions: `contents: write` and `pages: write` (needed for the force-push to `gh-pages`).
  * **`pkg` tooling:** GitHub's Ubuntu runners do **not** ship `pkg`. Either `apt-get install pkg` on the host or run the `pkg repo` step inside a FreeBSD VM. Do not assume it is present.
  * Downloads all ABI folders into a single tree (`FreeBSD:14:amd64/latest/`, `FreeBSD:15:amd64/latest/`).
  * Generates `meta.conf` and `packagesite.pkg` via `pkg repo` signed with an RSA private key stored in GitHub Actions Secret `PKG_SIGNING_KEY`.
  * Force-pushes the static repository tree (plus an `index.html` status/setup page, a `repo.pub` public key, and **.nojekyll** so Jekyll processing does not mangle or hide the tree) to the `gh-pages` branch.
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
| **Floating action tag** | `freebsd-vm@v1`-style refs can move or not exist. | Pin a concrete `v1.x.y` tag; bump deliberately. |
| **Branch mapping drift** | A train's configured `tools`/`ports`/`plugins` branch can be renamed or retired upstream. | `check-upstream.yml` verifies each configured branch exists and fails loudly otherwise; mapping lives in `versions.json`, fixed without YAML edits. |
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

* Confirm the current concrete `v1.x.y` tag of `vmactions/freebsd-vm` to pin (§5.1).
* Confirm the exact plugin build invocation (poudriere plugins tree vs per-plugin `make package`) and record the choice in §4.1.
* Confirm the `26.1` / `26.7` branches exist in `opnsense/tools`, `opnsense/ports`, `opnsense/plugins`; record renames in `versions.json`.
* Confirm the role of `make update VERSION=` in `opnsense/tools` for single-port builds (§5.2).
* Generate the signing keypair; export `repo.pub` (pkg); store the private key as `PKG_SIGNING_KEY` in the repo's Actions secrets (the apt-side `APT_SIGNING_KEY` belongs to the deferred sibling, §8).
* Seed files — `check-upstream.yml`, `build-packages.yml` (incl. the publish job), `versions.json`, `state.json`, `scripts/bump-ports.sh`, `README.md`, `.nojekyll`, `index.html` status page.
* Decide the AI-maintenance automation loop (bot-branch vs PR flow) and set a `daily_cap` on the fix-CI trigger.