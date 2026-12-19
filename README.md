# softether-build-opnsense

Automated, zero-cost CI/CD that compiles, signs and publishes **SoftEther VPN
packages for OPNsense** — a public `pkg` repository any OPNsense firewall can
consume with a two-file drop, rebuilt automatically when upstream moves.

The full design lives in [`doc/spec.md`](doc/spec.md) (single source of truth;
revision history in its §11).

## Packages

| Package | What it is |
| :--- | :--- |
| `softether` | SoftEther VPN **4.x RTM** (stable train) |
| `softether5` | SoftEther VPN **5.x** (stable/developer train) |
| `os-softether` | OPNsense GUI wrapper plugin for 4.x |
| `os-softether5` | OPNsense GUI wrapper plugin for 5.x |

4.x and 5.x install to the same binary paths (`vpnserver`, `vpncmd`, …) and
conflict with each other — install one train, not both.

## Build matrix

| OPNsense series | ABI | FreeBSD base | Status |
| :--- | :--- | :--- | :--- |
| 26.1.x | `FreeBSD:14:amd64` | 14.3 | active |
| 26.7.x | `FreeBSD:15:amd64` | 15.1 | active |
| 27.1.x | `FreeBSD:15:amd64` | 15.2 | staged (waits for its first point-release tag) |

Matrix rows live in [`versions.json`](versions.json) — adding or retiring a
series is a data edit, never a workflow edit. OPNsense series and FreeBSD
releases are deliberately kept distinct (spec §2).

## Quick start on the firewall

1. Download the public key to `/usr/local/etc/ssl/certs/softether-repo.pub`
   (published as [`repo.pub`](https://cloud-related.github.io/softether-build-opnsense/repo.pub)
   on the package site).
2. Create `/usr/local/etc/pkg/repos/SoftEther.conf`:

   ```ucl
   SoftEther: {
     url: "https://cloud-related.github.io/softether-build-opnsense/${ABI}/latest",
     signature_type: "PUBKEY",
     pubkey: "/usr/local/etc/ssl/certs/softether-repo.pub",
     enabled: yes,
     priority: 10
   }
   ```

3. `pkg install -y os-softether5` (or `os-softether` for the 4.x train).

**Rollback:** the site always keeps the last *two* successful build
generations — point the URL at `/previous` instead of `/latest` to pin the
prior generation while a fix lands (spec §9).

## Firewall notes

- SoftEther's default listener is **port 443**, which collides with the
  OPNsense WebGUI — move it to **TCP 5555** (or any free port).
- For a local bridge, assign SoftEther a **dedicated physical NIC**: on
  FreeBSD, bridging to an interface that already carries an IP loops
  (`if_bridge`).

## How it works

```
check-upstream.yml (every 6 h)          build-packages.yml
  poll SoftEther 4.x HEAD  ─┐             matrix: one row per active series
  poll SoftEther 5.x HEAD  ─┤   dispatch    per row: FreeBSD 14/15 VM,
  poll plugin fork HEAD    ─┼──────────►    poudriere, three null-mounted
  poll OPNsense point tags ─┘               trees, seed-repo plugin deps
                                            │
                                            ▼
                                        publish: collect, rotate
                                        latest → previous, sign with
                                        pkg repo, force-push gh-pages
```

- **Poller** ([`.github/workflows/check-upstream.yml`](.github/workflows/check-upstream.yml)):
  compares upstream HEADs and per-series point-release tags against
  [`state.json`](state.json); commits the update (which also resets GitHub's
  60-day cron pause) and dispatches the builder with the affected series.
  A monthly quiet-month no-op commit keeps the pause from firing.
- **Builder** ([`.github/workflows/build-packages.yml`](.github/workflows/build-packages.yml)):
  one pinned `vmactions/freebsd-vm@v1.6.1` VM per matrix row running
  [`scripts/build-in-vm.sh`](scripts/build-in-vm.sh) — checkout of the
  series' shared point-release tag, plugin overlay from the preserved fork
  (`mimugmail/plugins`), version bumps
  ([`scripts/bump-ports.sh`](scripts/bump-ports.sh)), poudriere builds of
  both trains + both plugin variants, then a signed force-push of the whole
  package tree to `gh-pages`.
- The **`gh-pages` branch is the package repository and the retention store**
  (one-commit history; `latest` + `previous`). The status/setup page is
  [`index.html`](index.html), served by GitHub Pages with `.nojekyll`.

## Repository layout

| Path | Purpose |
| :--- | :--- |
| `doc/spec.md` | the specification (source of truth) |
| `versions.json` | build matrix: series ↔ ABI ↔ base release ↔ pinned tag |
| `state.json` | last-seen upstream HEADs / tags (the poller's memory) |
| `scripts/build-in-vm.sh` | one matrix row, end to end, inside the VM |
| `scripts/bump-ports.sh` | port version bumps against upstream releases |
| `.github/workflows/` | poller + builder |
| `index.html`, `.nojekyll` | the Pages site carried into `gh-pages` |

## Maintenance secrets

| Secret | Used by |
| :--- | :--- |
| `PKG_SIGNING_KEY` | publish job — the RSA private key signing the repo (`repo.pub` is derived from it at publish time) |

Cost: the repo is public, so Actions minutes are free; two generations of
small packages sit well inside the Pages site budget (spec §10).

## License / provenance

SoftEther VPN is NetBridge's; the packaging, the plugin overlay and the
pipeline are this repository's. The plugin source is preserved in
[`mimugmail/plugins`](https://github.com/mimugmail/plugins) after its removal
from `opnsense/plugins` (2025-08) — see spec §4.1.