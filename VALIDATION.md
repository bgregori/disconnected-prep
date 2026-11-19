# Validation record

What in this repository has actually been executed against real
infrastructure, and what has not. Kept so that anyone handed this repo can
tell proven behaviour from reasoned behaviour.

## Environment

End-to-end run on 2026-10-02 against a purpose-built disconnected AWS
sandbox:

| | Connected bastion | Disconnected registry host |
|---|---|---|
| OS | RHEL 9.6 (Plow) | RHEL 9.6 (Plow) |
| FIPS 140-3 | enabled (`fips_enabled=1`) | enabled |
| DISA STIG | applied | applied |
| `umask` | `0077` | `0077` |
| SELinux | Enforcing | Enforcing |
| `fapolicyd` | **active** | inactive |
| `firewalld` | active | active |
| Size | 4 vCPU / 15 GB / 499 GB | 2 vCPU / 7 GB / 200 GB + 500 GB |
| Network | internet via IGW | **no route to internet** |

The private subnet had no NAT gateway, no internet gateway route and no VPC
endpoints — a genuine airgap, not a simulated one. Transfer between the two
went over the internal subnet, standing in for removable media.

Content mirrored: OpenShift **4.21.34** platform + `compliance-operator` +
`file-integrity-operator` + 3 diagnostic images = **202 images**, then a
second pass adding the GitOps operator.

> This run predates the `graph: true` default, so it mirrored neither the
> graph-data image nor `cincinnati-operator`. Every size and timing
> figure below is therefore a floor for the current default, not a match
> for it. The OSUS path was first exercised end to end in the
> [third pass](#third-pass-install-and-osus-upgrade-2026-10-26).

## Verified

| Step | Result |
|---|---|
| `10-fetch-binaries.sh` | oc + oc-mirror installed, SELinux relabelled, fapolicyd allowlisted; both execute afterwards |
| `00-preflight.sh` | Correctly identified FIPS, umask, SELinux, fapolicyd, disk, reachability, and the two genuine blockers |
| `12-compose-imageset.sh` | Valid YAML; version variables substituted; multi-profile operator merge correct |
| `13-catalog.sh` | Catalog FBC extracted (150 packages); all 8 profile packages/channels validated |
| `15-dry-run.sh` | Resolved 202 images; produced `mapping.txt` and `missing.txt` |
| `20-mirror-to-disk.sh` | 202/202 mirrored; 29 GB archive; staged to dated export |
| `30-package-transfer.sh` | Bundle assembled; SHA256 manifest over all 7 files incl. the 29 GB archive |
| Transfer | 29 GB moved across the airgap |
| `50-install-registry.sh` | Quay installed under `umask 0077`; **config dirs came out 755/644**, i.e. the umask workaround is load-bearing and works |
| `60-push-to-registry.sh` | Checksum gate passed; 191/191 release + 8/8 operator images pushed; all cluster resources generated |
| `70-extract-installer.sh` | **`openshift-install-fips` 4.21.34 extracted from the local registry** |
| `80-verify-mirror.sh` | **7 / 7 checks passed** |
| `90-handoff.sh` | Bundle assembled, `imageDigestSources` generated from the real IDMS, checksums verify |
| CA trust | `curl` without `-k` returns 401 — TLS chain accepted from the system trust store |
| systemd drop-in | Present and active in `systemctl --user cat quay-app.service` |
| Non-interactive login | `podman login --password-stdin` succeeds |

The strongest single result is the installer extraction, because it
exercises registry auth, TLS trust, IDMS resolution and release-payload
completeness in one command. The extracted binary reported 4.21.34 with a
release image reference resolving to the **local** registry, not quay.io.

### Incremental mirroring — measured

The central correction this repo makes to commonly circulated guides.
Two UBI images, same cache throughout:

| Run | Destination | Cache | Archive |
|---|---|---|---|
| 1 | `mirror-out` — no history | cold | **186 M** |
| 2 | `mirror-out` — history present | warm | **649 K** |
| 3 | fresh directory | **warm** | **186 M** |

Run 3 isolates the mechanism: a warm cache makes a re-mirror *fast*, but
only the history at `<destination>/working-dir/.history/` makes the archive
*small*. A new dated output directory per run — a widely published
pattern — silently defeats incremental mirroring.

### Day-2 delta cycle, end to end

Full second pass: added the GitOps operator to the already-mirrored
baseline and ran config → mirror → package → transfer → push → verify.

| Step | Result |
|---|---|
| `13-catalog.sh --check` | 3 packages validated before mirroring |
| `20-mirror-to-disk.sh` | reported **DIFFERENTIAL**; archive **9.1 GB vs 29 GB** full |
| `30-package-transfer.sh` | archives only, no redundant tooling |
| Transfer | 9.1 GB across the airgap |
| `60-push-to-registry.sh` | 216 images; one transient failure, retry succeeded |
| `80-verify-mirror.sh` | 7 / 7 |
| Content check | gitops images pullable **from the mirror by digest** |

Confirms the whole of `docs/09-day2-delta.md`, not just the archive-size
mechanism.

### Size estimation — measured, then removed

A size estimator was built, tested and subsequently **removed from the
repository** in favour of flat "provision 500 GB on the registry host"
guidance. The measurements it produced are retained here because
`docs/10-capacity-planning.md` rests on them.

Two findings worth keeping:

**Sampling does not work for container image sizes.** The first version
sampled N images and extrapolated. Against the same 202-image set:

| Sample | Estimates across runs |
|---|---|
| 15 | 21, 25, 29 GiB |
| 40 | 32, 40, 52 GiB |

A 2.5× swing on identical input, and the 95% interval at `SAMPLE=15`
(18–23 GiB) excluded the real archive size. Image sizes are heavily skewed,
so whether a few large images land in the sample dominates the result. Any
future attempt at estimation should read every manifest, not sample.

**Deduplication by layer digest matters.** Reading all 202 manifests and
deduplicating gave **22.4 GiB** across 347 unique layers, against 36 GiB
counted per-image — a 37% shared-layer saving. Measured actuals for that
run:

| Location | Measured |
|---|---|
| connected cache | 25.4 GiB |
| archive | 28.5 GiB |
| export dir (archive + binaries) | 29.3 GiB |
| import dir (archive + d2m working-dir) | **32.6 GiB** |
| registry host extraction cache | 25.2 GiB |
| registry storage (podman graphroot) | 27.0 GiB |
| **connected host total** | **53.9 GiB** |
| **registry host total** | **84.8 GiB** |

The registry host consumed ~3.8× the deduplicated download, because
imports, extraction cache and registry coexist. The import directory was
the single largest consumer — disk-to-mirror writes its `working-dir/` at
the `--from` path alongside the archive.

All of which sits comfortably inside a 500 GB registry host, which is why
the flat recommendation holds.

### Marginal growth costs (for capacity planning)

Deduplicated, measured on the same environment:

| Content | Total | Marginal |
|---|---|---|
| OCP 4.21.34 platform, amd64 | 21.3 GiB | — |
| + a second z-stream (4.21.33) | 39.9 GiB | **+18.6 GiB** |
| + virtualization (CNV) operator | 25.9 GiB | **+4.6 GiB** |
| + compliance + file-integrity + 3 diagnostic images | 22.4 GiB | **+1.1 GiB** |

Consecutive z-streams reused only 33% of layers and 13% of bytes — release
payload images are rebuilt wholesale between z-streams, so each retained
version costs close to a full payload. This is the basis for
`docs/10-capacity-planning.md`.

### Timings (small hosts; treat as upper bounds)

| Operation | Time |
|---|---|
| Mirror 202 images to disk | 14m53s (≈7m pull, ≈8m tarball) |
| Delta mirror (one operator added) | 6m16s |
| Push 202 images to Quay | 27m10s |
| SHA256 over 29 GB | several minutes on 2 vCPU, and it happens twice |
| Quay healthy after installer exits | ~80 s (502 → 503 → 200) |
| Catalog FBC extraction | ~2 min, cached thereafter |

## Second pass: the script path, 2026-10-09

The first pass was executed by hand. This one ran `scripts/` end to end on
a freshly provisioned sandbox — the same hardened shape (RHEL 9.6, FIPS
enabled, SELinux enforcing, `umask 0077`, fapolicyd active) but a clean
build, so nothing was pre-warmed by earlier manual work.

| Step | Result |
|---|---|
| `00-preflight` pass 1 | Failed as designed on missing tooling; found a bug in its own TMPDIR probe |
| `10-fetch-binaries` | Clean, including `restorecon` and the fapolicyd allowlist |
| `12-compose-imageset` / `15-dry-run` | 203 images resolved |
| `20-mirror-to-disk` | **192/192, 8/8, 3/3 — 14m27s** |
| `30-package-transfer` | Bundle with archive, binaries, repo, SHA256 manifest |
| `50-install-registry` | Three fapolicyd failures first; clean once fixed |
| `60-push-to-registry` | 200/203, then **3/3 on retry — 21m47s, then 11m35s** |
| `70` / `80` | Installer extracted; **verification 7 passed, 0 failed** |
| `90-handoff` | 936 MB bundle, three correct `imageDigestSources` entries |

### Measured, on a 500 GB `/data` and a 199 GB root

| Where | Size |
|---|---|
| connected cache | 26 GB |
| connected `mirror-out` | 33 GB |
| connected export | 30 GB |
| registry import | 34 GB |
| registry cache | 26 GB |
| podman graphroot (the images) | 28 GB |
| `QUAY_ROOT` | **32 KB** |
| handoff bundle | 936 MB |
| **registry host total** | **93 GB of /data** |

`QUAY_ROOT` at 32 KB against 28 GB of image storage is the clearest
possible statement of why `--quayRoot` is not where to point your large
volume.

### What this pass proved that the by-hand pass could not

Every by-hand fix held under the scripts: the subuid arithmetic derived
host UID 101000 unaided, `quay-config` came out `drwxr-x---+` with
`user:101000:r-x` and `other::---`, the auth file carried only `auth`, and
`/v2/` answered 401 without `-k`. The `~/.bashrc` umask window was removed
by its `trap` on three *failed* installs, which is the case it exists for.

It also showed that a fresh `/data` really is `unlabeled_t` until
relabelled, which the SELinux fix had been written on reasoning alone.

### Not covered

Credential rotation was written from this run but only partly exercised:
the auth file's reversibility, the API's refusal of basic auth, and
`podman login`'s safe failure were confirmed; the UI steps and the
two-robot least-privilege layout were not. No cluster has been installed
from any of these mirrors.

## Third pass: install and OSUS upgrade, 2026-10-26

The first run to go past the handoff. It mirrored 4.21.39, installed a
single-node cluster from the handoff bundle, set up OSUS, then mirrored
4.22.19 and upgraded the cluster through OSUS. The repo stayed at commit
`e7ff5c9` from start to finish, and no script or doc was changed during
the run. Two earlier attempts on 2026-10-22 and 2026-10-23 each needed
fixes partway through. Those fixes are the commits leading up to
`e7ff5c9`, and neither attempt counts as a validation.

The sandbox had the same hardened shape as before (RHEL 9.6, FIPS, STIG,
SELinux enforcing, fapolicyd active on both hosts), plus a KVM host running
the cluster node as a VM, booted over Redfish virtual media. Neither
release was in a `stable-` channel yet, so the run used `fast-4.21` and
`fast-4.22`.

| Step | Result |
|---|---|
| `12-compose-imageset none` | base only: platform, `graph: true`, `cincinnati-operator` |
| `15-dry-run` | 199 images |
| `20-mirror-to-disk` | **192/192, 4/4, 3/3 — 26m57s**, 29 GB |
| `40` → `90` on the registry host | registry with the environment's own CA; **push 199/199 in 30m**, no 405s; **verify 7/7** |
| `70-extract-installer` | wrote the fapolicyd shared-library rule; the agent ISO then built with no manual fapolicyd change |
| SNO install from the bundle | `fips: true`, `imageDigestSources` and the trust bundle taken from `install-config-fragment.yaml`; **install complete** |
| 08 post-install and OSUS | catalog `READY` → operator `Succeeded` first time → `UpdateService` → `RetrievedUpdates=True` |
| Delta, per 09 (`shortestPath`) | **2 releases, 391 images**; DIFFERENTIAL, 29 GB, 26m33s |
| Delta push → verify → handoff | **384/384, 4/4, 3/3 in 27m30s; verify 7/7**, version checks read `maxVersion` |
| 09 cluster side | channel `fast-4.22` → OSUS offered **4.22.19** → `oc adm upgrade --to` |
| Upgrade | **4.22.19 in 57 minutes**, `verified=true`; 34/34 operators on 4.22.19 |

`verified=true` means the cluster checked the 4.22.19 release signature
offline, against the `mirrored-release-signatures` ConfigMap from the delta
bundle. A missing or wrong signature would have stopped the upgrade there.

### Measured, on a 500 GB `/data`

| Where | Size |
|---|---|
| connected cache | 47 GB |
| connected `mirror-out` | 36 GB |
| connected exports (initial + delta) | 30 GB + 29 GB |
| registry imports (initial + delta) | 33 GB + 36 GB |
| registry cache | 47 GB |
| podman graphroot (both releases + OSUS) | 49 GB |
| **registry host total** | **171 GB of /data** |

Two releases from different minor versions almost doubled every figure
from the 2026-10-09 pass. Minor releases share few layers, and the delta
archive (29 GB) was nearly as big as the initial one.

### What this pass proved that the earlier ones could not

- **The handoff bundle installs a cluster.** `imageDigestSources`,
  `additionalTrustBundle` and `pull-secret.json` came straight from the
  bundle, and the agent ISO pulled everything from the mirror.
- **OSUS works offline from a `graph: true` mirror,** using the steps 08
  documents. With the release images and the graph-data image on the local
  registry, the cluster was offered 4.22.19 and upgraded by version, with
  no `--to-image` and no `--allow-explicit-upgrade`.
- **IDMS/ITMS changes reload CRI-O without rebooting the node.**
- **The cross-minor delta mirrors exactly the upgrade path** when the range
  starts at the installed version and sets `shortestPath: true`, as 09
  describes.

### Not covered

The install-side steps (`install-config.yaml`, `agent-config.yaml`, booting
the node) come from the sandbox repository, not this one. Credential
rotation and the two-robot layout in 05 are still unexercised. The
`init` password was left as generated.

## Bugs this testing found and fixed

Twenty-two. Every one passed local syntax and logic review and still failed
on real hardware. Listed worst-first.

### Would have broken an install

1. **`imageDigestSources` was generated empty.** oc-mirror 4.21 writes IDMS
   entries as `- mirrors:` first and `source:` second; the generator
   assumed the reverse and silently matched nothing. The handoff bundle
   would have shipped a blank `imageDigestSources:` — exactly the omission
   the docs call the most common cause of a hung disconnected bootstrap.
   Now parses both orderings and **refuses to emit an empty or mirror-less
   block**.
2. **`--quayRoot` does not hold the images.** Measured: 8 files, 32 KB. The
   images go to a podman volume under `$HOME`. Following the usual "point
   `--quayRoot` at a 500 GB partition" advice, you provision a large
   `/data` and then fill the root filesystem. Preflight now checks
   `podman info --format '{{.Store.GraphRoot}}'`.
3. **`oc adm release extract --authfile` is not a flag.** `oc` uses
   `-a/--registry-config`; only `oc-mirror` uses `--authfile`. Hard-failed
   the installer extraction, and the same error was in `oc adm release
   info` and `oc image info` in script and docs.
4. **`oadp-operator` is not a package.** It is **`redhat-oadp-operator`**,
   channel `stable`, not `stable-1.4`. Both wrong, inherited unverified
   from the source guide. Its bundles are named `oadp-operator.vX.Y.Z`,
   which is why the wrong name looks right.

### Would have aborted or hung a run

5. **Blocking `confirm` on a non-TTY.** The tmux advisory consumed EOF and
   died as `Aborted by user.`, killing a backgrounded push. `confirm` now
   refuses to prompt without a TTY; the tmux check is advisory only.
6. **`podman login` fell back to an interactive prompt**, hanging
   non-interactive runs and reporting it as `reading username: EOF`.
7. **`tar --exclude` placement.** GNU tar (RHEL 9) requires it *before* the
   path arguments; BSD tar (macOS, where this was written) is lenient.
   Under `set -e` this aborted packaging.
8. **Quay health race.** `mirror-registry install` reports success ~80 s
   before Quay serves traffic.
9. **A partial push died silently.** oc-mirror exits non-zero when some
   images fail but still generates cluster resources; `set -e` killed the
   script before it could report either. Now surfaces the error log and
   retry command, then exits non-zero.
10. **Removing `set -a` broke the composer.** The fix for the `REGISTRY_*`
    collision stopped exporting config, and the composer read
    `OCP_CHANNEL` via `os.environ` in a subprocess. Caught only by
    re-running the full flow.

### Wrong results or false alarms

11. **oc-mirror requires `umask 0022`** for *every* invocation, including
    the connected-side mirror — not just the registry install.
12. **Manifest lists broke the catalog check.** `oc image info` errors
    rather than reporting on a multi-arch image, so a healthy catalog was
    reported unpullable. Needs `--filter-by-os`.
13. **Signature artifacts are files, not a directory.** oc-mirror 4.21
    writes `signature-configmap.{json,yaml}`; upstream docs describe a
    `signatures/` directory. Verify check and `oc apply` instructions were
    both wrong.
14. **`REGISTRY_*` namespace collision.** Exporting `REGISTRY_HOST`/`PORT`
    made oc-mirror's embedded docker/distribution log `Ignoring
    unrecognized environment variable`. A recognised name would have
    silently reconfigured its internal registry.
15. **False-positive fapolicyd check.** Preflight probed `oc-mirror version
    --client`, invalid for that tool, reporting a working binary as broken.
16. **Binary install reported success without verifying** — printed an
    empty version string instead of failing.
17. **`oc-mirror list operators` does not work on a STIG host.** `list`,
    `describe` and `init` are v1-only and need `--v1`; the v1 path unpacks
    an embedded binary into a temp directory and execs it, which fapolicyd
    refuses. `TMPDIR` is honoured but does not help — the binary is
    untrusted wherever it lands. Replaced with `scripts/13-catalog.sh`.

### Incomplete output

18. **`oc` missing from the handoff bundle** — looked only in `binaries/`,
    but `oc` lives on `PATH`.
19. **`imageset-config.yaml` missing from the handoff bundle** — on the
    registry host it arrives with the archive, not in `config/`.
20. **The "binaries already transferred" marker was per-export.** It lived
    in the export directory, which is new every run, so each delta
    re-shipped ~840 MB of tooling. Moved to
    `${OCP_AIRGAP_ROOT}/.binaries-transferred`.
21. **The size estimator sampled a heavy-tailed distribution** and swung
    2.5× between runs; see above.

### Found on 2026-11-19, composing a 4.22 virtualization mirror

22. **`13-catalog.sh` called real packages missing.** It read only
    `<package>/catalog.json`, but a file-based catalog may use any file
    names, and 34 of the 151 packages in the 4.22 Red Hat catalog do not
    have a `catalog.json`: `netobserv-operator` ships `index.json`, ODF one
    file per bundle plus `package.json` and `channel-*.json`, ACM only YAML.
    `--check` failed `netobserv-operator` as `PACKAGE NOT IN CATALOG` while
    the package sat in the cache with a valid `stable` channel. It now reads
    every `.json` and `.yaml` under the package directory, and says it cannot
    read a YAML-only package when PyYAML is missing instead of calling it
    absent. Re-checked against netobserv, ODF and ACM, with and without
    PyYAML.

### fapolicyd blocks interpreters, not just binaries

Worth separating out, because it constrains how this repo may be written.

fapolicyd governs `open` as well as `execute`, and its `%languages` policy
prevents an interpreter opening a script libmagic classifies as source
unless it is in the trust database:

| File | libmagic type | Result |
|---|---|---|
| `print(1)` | `text/plain` | runs |
| real script with imports/functions | Python source | **EPERM** |

A trivial test passes and a real helper fails, which sends you looking in
the wrong place. `fapolicyd-cli --file add` fixes one file; piping via
stdin avoids it entirely.

Every script here already uses `python3 - <<EOF`, so the repo is
unaffected — but shipping a `.py` helper would not work on a hardened host.
Recorded in `docs/appendix-fips-stig.md` as a constraint for anyone
extending it.

### Not a bug, but worth knowing

A transient `405 METHOD NOT ALLOWED` on Quay's bearer-token endpoint failed
the first push at 3/202 images, and recurred on the delta push — so it is a
property of concurrency against a small registry host, not a one-off. Quay
was healthy throughout. Lowering to `--parallel-images 2 --parallel-layers
2` and re-running completed both. One multi-arch image (`support-tools`)
still failed on one architecture.

Retries are expensive: each push re-verifies the checksum (~5 min for
29 GB on 2 vCPU) and re-extracts the archive (~11 min). `SKIP_CHECKSUM=true`
and a `.checksum-verified` marker were added for this, and verified on the
delta retry.

### Also established

- **The dry-run gate does catch bad package names** — it fails with
  `collection error: no related images found` and writes no mapping. But it
  never names the offending package, which is why `13-catalog.sh --check`
  exists.
- **`oc image extract` needs a trailing slash** on a directory source path
  (`--path "/configs/:dest"`). Without it the command exits 0 and extracts
  nothing.
- **A `maxVersion` outside the channel is silently clamped.** `4.21.36`
  exists in the clients directory but not in the `stable-4.21` graph (73
  releases, head 4.21.34); oc-mirror mirrored one release without comment.
- **Quay's `_catalog` endpoint rejects basic auth** (401) — it requires the
  bearer-token flow. Verify content with `oc image info` by digest instead.
- **Mirrored operator images are digest-referenced, not tagged.** Checking
  `repo:latest` against the mirror fails even when the content is present.

## Not verified

Be explicit about the gaps.

- **Topologies other than single-node.** The third pass installed and
  upgraded one SNO cluster from the handoff bundle. Compact and multi-node
  installs have not been run from these mirrors.
- **`appendix-byo-registry.md`** — Artifactory/Harbor/Nexus paths are
  reasoned from documented behaviour, not executed.
- **Profiles are name/channel-validated** against the live v4.21 catalog
  (all 8 packages), and `virtualization`, `compliance-stig` and `gitops`
  have been resolved by a dry run or mirrored. `storage-lvms`,
  `backup-oadp` and `security-acs` have not been mirrored end to end, so
  their image counts and sizes are unmeasured.
- **Architectures other than `amd64`.**
- **Multi-segment archives.** `archiveSize` was never exceeded, so archive
  splitting is untested.
- **Recovery procedures** in `09-day2-delta.md` (lost archive, corrupted
  cache, cache restore from archives).
- **`oc-mirror delete` and Quay garbage collection.** The pruning workflow
  in `10-capacity-planning.md` is from upstream documentation and the
  observed `DEFAULT_TAG_EXPIRATION: 2w` setting; it has not been executed.
- **Capacity projections beyond the measured marginal costs.** The
  multi-year model extrapolates from one architecture and one content
  profile.

## Reproducing

```sh
# ===== RUN ON: CONNECTED BASTION =====
cp config/prep.env.example config/prep.env   # edit for your environment
ROLE=connected ./scripts/00-preflight.sh
```

Then follow `README.md` in order.
