---
title: "Day-2 delta updates"
description: >-
  Adding a z-stream upgrade or a new operator to an existing disconnected environment, moving tens of gigabytes instead of hundreds.
---

# Day-2 delta updates

Adding a z-stream upgrade or a new operator to an existing disconnected
environment.

This is the same pipeline as the initial run, with one thing that must be
right: **reuse the persistent state**. Done correctly, a z-stream bump
transfers tens of gigabytes instead of hundreds.

---

## How incremental mirroring actually works

`oc-mirror` keeps a history of what it has already archived at
`<destination>/working-dir/.history/`. On a run against the **same**
destination it compares against that history and writes only new blobs.

Two consequences that are easy to get backwards:

> **A new output directory produces a full archive.** No history means no
> baseline. Dated per-run output directories — a pattern that looks tidy and
> appears in several published guides — silently defeat incremental
> mirroring entirely.

> **`oc-mirror` deletes existing `mirror_*.tar` from the destination before
> each run.** Archives you have not yet transferred will be gone. This repo
> stages copies into `exports/<tag>/` after every run for exactly this
> reason.

The layer cache (`--cache-dir`) is a separate mechanism: it avoids
re-downloading from upstream. The history controls what goes into the
archive. You want both preserved.

### Measured

Verified on RHEL 9.6 with `oc-mirror` 4.21, mirroring two UBI images:

| Run | Destination | Cache | Archive |
|---|---|---|---|
| 1 | `mirror-out` — no history | cold | **186 M** |
| 2 | `mirror-out` — history present | warm | **649 K** |
| 3 | fresh directory | **warm** | **186 M** |

Run 3 is the one that matters. The cache was warm, so almost nothing was
downloaded and the run was quick — but the archive was full size again,
because the new destination had no history. A warm cache makes a re-mirror
*fast*; only the history makes the resulting archive *small*.

If you transfer archives across an airgap, the archive size is what you
actually care about.

---

### Measured on a real delta

Adding one operator (GitOps) to an existing 202-image mirror:

| | Initial mirror | Delta |
|---|---|---|
| Archive | 29 GB | **9.1 GB** |
| Mirror wall clock | 14m53s | 6m16s |
| Transfer | binaries + repo + archive | archive only |

9.1 GB is larger than "one operator" sounds, because the GitOps `latest`
channel carries many bundle versions and the Argo CD images are sizeable.
The saving is real but it is proportional to what actually changed — do not
promise a customer that every delta is small.

### Why a differential archive can be far bigger than what changed

oc-mirror v2 archives its whole `working-dir`, and
`working-dir/operator-catalogs/<catalog>/<digest>/` keeps a copy of every
catalog digest it has ever pulled: the catalog image plus one filtered
catalog per configuration, about 3 GB for `redhat-operator-index` and 2.5 GB
for `certified-operator-index`. Nothing prunes them. A floating catalog tag
(`:v4.22`) resolves to a new digest whenever Red Hat republishes the index,
several times a day, so every such run adds another copy, and every later
archive carries all of them.

Measured: a top-up of three images (stage 8 of a cumulative configuration)
produced a **41 GB** archive. Its contents:

| Part of the archive | Size |
|---|---|
| `working-dir/operator-catalogs/` — 11 catalog digests from 7 runs | **35.7 GB** |
| `docker/registry/v2/blobs` — the actual new blobs | 4.9 GB |
| graph data, release metadata, logs | 0.6 GB |

The 4.9 GB of real content was `rhel9/rhel-bootc` rebuilt upstream under the
same tag (2.1 GB), `ubi9/go-toolset` (1.3 GB), the two republished catalog
images (1.1 GB), `rhel9/support-tools` (0.2 GB), syft and ubi-micro. The
incremental history worked as designed; the dead catalogs came on top.

The archive grew run by run the same way (25 → 29 → 35 → 41 GB for stages
5–8), and the push pays for it twice: the registry host extracts every byte
before it pushes anything (11 minutes for 41 GB on a 2 vCPU host with a gp3
volume).

`20-mirror-to-disk.sh` now deletes `working-dir/operator-catalogs/` before
each run (`PRUNE_CATALOG_WORKDIR="true"`, the default). oc-mirror pulls the
current catalog again, which took under a minute for both catalogs, and the
archive carries just that one (~6 GB). To also stop catalog churn from
pulling new operator versions into a top-up, pin the catalogs by digest in
the profiles (`redhat-operator-index@sha256:...`) and move the pin
deliberately.

### Top up a few images (delta-only mode)

A differential run still **walks every image** in the cumulative
configuration: the stage 8 run spent 34 minutes checking ~590 images to
find three new ones, and the push walks the same ~590 again (17 minutes at
1/1). For a top-up of a handful of `additionalImages`, compose a
configuration of only those and mirror it in its own workspace:

```sh
# ===== RUN ON: CONNECTED BASTION =====
# 1. a delta config: the named profiles' additionalImages, plus any --image
./scripts/12-compose-imageset.sh --delta ld-supply-chain-tasks \
  --image registry.redhat.io/ubi9/ubi-micro:latest
#    -> ${DELTA_IMAGESET_CONFIG} (config/imageset-delta.yaml)

# 2. mirror it under a NEW tag
DELTA=true EXPORT_TAG=2026-11-25_topup-syft ./scripts/20-mirror-to-disk.sh

# 3. package and transfer as usual (archive, config, SHA256SUMS, DELTA marker)
EXPORT_TAG=2026-11-25_topup-syft ./scripts/30-package-transfer.sh
```

```sh
# ===== RUN ON: REGISTRY HOST =====
EXPORT_TAG=2026-11-25_topup-syft ./scripts/60-push-to-registry.sh
```

What the scripts do differently in delta mode:

- **Its own workspace.** oc-mirror writes to `${DELTA_MIRROR_OUT}`
  (`mirror-out-delta/`), not `${MIRROR_OUT}`; the layer cache is shared.
- **Seeded history.** Before the run the full workspace's newest
  `.history-*` file is copied into the delta workspace, so the archive holds
  only blobs no earlier archive carried — the same contract as any
  differential archive: the registry host's cache supplies the rest. After
  the run the delta's history is copied back, so the next full run does not
  ship those blobs again.
- **A `DELTA` marker in the export.** `60-push-to-registry.sh` then pushes
  with the import's own (delta) configuration, never the full one.
- **Renamed mirror sets.** oc-mirror names its sets `idms-generic-0`,
  `itms-generic-0` on every run. Applied as generated, a delta's set would
  **replace** the cumulative one and the cluster would lose every other
  mirror entry. The push suffixes the names with the tag
  (`idms-generic-0-2026-11-25-topup-syft`) so they are added alongside.
- **additionalImages only.** The composer and the mirror step refuse
  platform and operator content. A delta's push would publish a catalog
  filtered down to the delta's packages over the tag the cluster's
  CatalogSource reads. Operators go through the full composition.
- **The full configuration stays the source of truth.** Add the same
  profiles to the full composition as well, so the next full run
  (and a rebuild from scratch) still describes everything the registry
  holds.

Measured, four digest-pinned images already in the registry (the
mechanics, with nothing new to move):

| | Full differential (stage 8) | Delta mode |
|---|---|---|
| Mirror-to-disk | 34m15s | **56 s** |
| Archive | 41 GB | **30 MB** |
| Push (registry host), 1/1 | 28m01s (11m10s extraction, 16m51s walk) | **1m28s** (58 s extraction, 9 s walk) |

> Working without this repo? Skip to
> [the whole cycle by hand](#the-whole-cycle-by-hand) — the same six
> commands, written out.

## Connected bastion

### 1. Update the configuration

For a z-stream upgrade, two things change: the version you are mirroring
and the tag that identifies this run. By hand, the version goes into the
ImageSetConfiguration you edit below, and the tag is the export directory
you create — `2026-12-01_z-stream-4.21.36` in the examples that follow.
Dating the tag and naming its purpose is what makes the export directory
self-describing a year later.

> Using the scripts? Both are in `config/prep.env`:
>
> ```sh
> # ===== EDIT IN: config/prep.env on the CONNECTED BASTION =====
> OCP_VERSION="4.21.36"        # was 4.21.34
> EXPORT_TAG="2026-12-01_z-stream-4.21.36"
> ```

Then regenerate with the same profiles as before:

```sh
# ===== RUN ON: CONNECTED BASTION =====
./scripts/12-compose-imageset.sh virtualization storage-lvms compliance-stig
```

To mirror an upgrade *path* rather than replace the pinned version, set a
range by hand in the generated config:

```yaml
    channels:
      - name: stable-4.21
        type: ocp
        minVersion: 4.21.34      # currently installed
        maxVersion: 4.21.36      # target
```

Keeping the installed version in range matters: it lets the cluster compute
an upgrade edge rather than discovering only an unreachable target.

A range mirrors **every release in the channel between the two versions**,
not just the two ends. Add `shortestPath: true` to mirror only the releases
on the upgrade path:

```yaml
    channels:
      - name: fast-4.22
        type: ocp
        minVersion: 4.21.39      # currently installed
        maxVersion: 4.22.19      # target
        shortestPath: true
```

Measured on that range: without `shortestPath` the dry run resolved 21
releases (4.21.39 plus every 4.22.0 through 4.22.19), 4,039 images. With it,
the dry run resolved two releases, 391 images, because 4.21.39 has a direct
edge to 4.22.19. When there is no direct edge, the path includes the
intermediate hops the cluster has to take anyway.

### Upgrading to a new minor version

Changing the minor version changes more than the version number. In
`config/prep.env`:

```sh
# ===== EDIT IN: config/prep.env on the CONNECTED BASTION =====
OCP_VERSION="4.22.19"
OCP_CHANNEL="fast-4.22"      # the target minor's channel, which also lists the 4.21 releases that lead into it
EXPORT_TAG="2026-10-22_upgrade-4.22.19"
```

Then recompose, and widen the range by hand as above. Three consequences:

- **The operator catalog moves to the new minor.** Composing derives the
  catalog tag from `OCP_VERSION`, so the config now names
  `redhat-operator-index:v4.22`. The push generates a second
  CatalogSource, `cs-redhat-operator-index-v4-22`, next to the 4.21 one.
  The cluster keeps using the 4.21 catalog until you apply the new one.
- **The archive is close to full size.** Releases in different minor
  versions share few layers, so history saves little. Measured: the
  4.21.39 → 4.22.19 delta was 32 GB, against 28 GB for the initial 4.21.39
  mirror. About 3.7 GB of that was catalog content the first archive had
  already carried. Plan transport for a full payload, not a z-stream delta.
- **The installer and verification read the top of the range.**
  `70-extract-installer.sh` and `80-verify-mirror.sh` compare `OCP_VERSION`
  with `maxVersion` in the imported config. That is the target, 4.22.19.

For a **new operator**, add the profile (or edit the generated config) and
leave the version alone.

### 2. Check what will move

```sh
# ===== RUN ON: CONNECTED BASTION =====
./scripts/15-dry-run.sh
```

`working-dir/dry-run/missing.txt` lists what is not already cached — a good
proxy for the real download size.

### 3. Mirror

```sh
# ===== RUN ON: CONNECTED BASTION =====
./scripts/20-mirror-to-disk.sh
```

Same `MIRROR_OUT` as before. The script reports which mode it is in:

```
[INFO]  Incremental history found -- this run produces a DIFFERENTIAL archive.
```

If it says `FULL archive` and you expected a delta, stop. Either the
history is gone or `MIRROR_OUT` changed.

### 4. Package

```sh
# ===== RUN ON: CONNECTED BASTION =====
./scripts/30-package-transfer.sh
```

Delta transfers carry only the archives, config and checksums — the tooling
is already on the other side.

---

## Registry host

### 5. Verify and push

```sh
# ===== RUN ON: REGISTRY HOST =====
: "${OCP_AIRGAP_ROOT:?set it first -- see 01-prerequisites.md}"
cd ${OCP_AIRGAP_ROOT}/imports/2026-12-01_z-stream-4.21.36
sha256sum -c SHA256SUMS

cd ${OCP_AIRGAP_ROOT}
EXPORT_TAG=2026-12-01_z-stream-4.21.36 ./scripts/60-push-to-registry.sh
```

Note this is the **full `oc-mirror` command**, with `--v2`, `--config` and
`--from`. A delta push is not a different or shorter command — abbreviated
forms seen in some guides are missing required flags.

### 6. Re-verify

```sh
# ===== RUN ON: REGISTRY HOST =====
EXPORT_TAG=2026-12-01_z-stream-4.21.36 ./scripts/80-verify-mirror.sh
```

For an upgrade, extract the matching installer too — the binary is
version-specific:

```sh
# ===== RUN ON: REGISTRY HOST =====
EXPORT_TAG=2026-12-01_z-stream-4.21.36 ./scripts/70-extract-installer.sh
```

### 7. Hand off

```sh
# ===== RUN ON: REGISTRY HOST =====
EXPORT_TAG=2026-12-01_z-stream-4.21.36 ./scripts/90-handoff.sh
```

Each delta produces new `cluster-resources/`, and they must be applied —
new content frequently means new mirror entries.

---

## The whole cycle by hand

Without this repo, the delta cycle is six commands. The only thing that
makes it a *delta* is reusing the same `--cache-dir` and the same `file://`
destination.

Steps 3 and 5 are the long ones. Run each in a session that survives a
dropped connection, on whichever host you are on at the time:

```sh
# ===== RUN ON: BOTH HOSTS =====
systemd-run --scope --user tmux new -s day2
# detach with Ctrl-b d · reattach later with: tmux attach -t day2
```

**Connected bastion**

```sh
# ===== RUN ON: CONNECTED BASTION =====
cd ${OCP_AIRGAP_ROOT}
umask 0022                       # oc-mirror requires 0022; STIG sets 0077

# 1. edit config/imageset-config.yaml -- bump the version, or add packages

# 2. check what will move (minutes, no download)
oc-mirror --v2 \
  --config config/imageset-config.yaml \
  --cache-dir ./cache \
  --authfile binaries/pull-secret.json \
  --dry-run file://./mirror-out

# 3. mirror -- SAME destination as last time, or you get a full archive
oc-mirror --v2 \
  --config config/imageset-config.yaml \
  --cache-dir ./cache \
  --authfile binaries/pull-secret.json \
  file://./mirror-out

# 4. stage a dated copy for transport, then checksum it
TAG=2026-12-01_day2
mkdir -p exports/${TAG}
cp mirror-out/mirror_*.tar config/imageset-config.yaml exports/${TAG}/
cd exports/${TAG} && \
  find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
```

A delta transfer needs only the archives, the config and the checksums —
the tooling is already on the far side.

**Registry host**

```sh
# ===== RUN ON: REGISTRY HOST =====
cd ${OCP_AIRGAP_ROOT}
umask 0022
TAG=2026-12-01_day2

# 5. verify the transfer, then push
cd imports/${TAG} && sha256sum -c SHA256SUMS && cd ${OCP_AIRGAP_ROOT}

oc-mirror --v2 \
  --config imports/${TAG}/imageset-config.yaml \
  --from file://${OCP_AIRGAP_ROOT}/imports/${TAG} \
  --cache-dir /data/cache \
  --authfile binaries/mirror-pull-secret.json \
  docker://registry.example.com:8443

# 6. the regenerated manifests -- apply these to the cluster
ls imports/${TAG}/working-dir/cluster-resources/
```

`--from` must be an **absolute** path. `--config` is required even here.

If the push reports failures, it is resumable — lower the concurrency and
run it again:

```sh
# ===== RUN ON: REGISTRY HOST =====
oc-mirror --v2 --config ... --from ... --cache-dir ... --authfile ... \
  --parallel-images 2 --parallel-layers 2 \
  docker://registry.example.com:8443
```

Transient `405 METHOD NOT ALLOWED` errors on the registry's token endpoint
are common when pushing many images at once to a small registry host, and
this is the remedy. See [troubleshooting.md](troubleshooting.md).

### Confirming the new content actually landed

Mirrored operator images are referenced **by digest, not by tag**, so
checking `repo:latest` against the mirror fails even when the content is
present. Take a digest from the push output and resolve it against the
mirror:

```sh
# ===== RUN ON: REGISTRY HOST =====
oc image info --registry-config binaries/mirror-pull-secret.json \
  --filter-by-os linux/amd64 \
  registry.example.com:8443/<repo>@sha256:<digest>
```

---

## Cluster side (not this repo)

Steps 1–7 above are online: mirroring, transfer and push all run beside a
live cluster, which keeps serving from the registry throughout and sees
nothing new until the manifests below are applied. Only the upgrade itself
disrupts anything.

What the install side does with a delta. Apply the same files as after the
install, from the **new** bundle, giving the update service its namespace:

```sh
# ===== RUN ON: THE CLUSTER (install side) =====
cd <new bundle>/cluster-resources
oc apply -f idms-oc-mirror.yaml -f itms-oc-mirror.yaml \
  -f signature-configmap.yaml -f cs-*.yaml -f cc-*.yaml
oc apply -n openshift-update-service -f updateService.yaml
```

`oc apply -f cluster-resources/` on its own does not work here.
`updateService.yaml` has no namespace, so it lands in whatever namespace
your session is using, not next to the running service.

The signature ConfigMap has the same name in every bundle, so applying it
replaces the previous one. It carries signatures only for the releases in
this delta's config. That is fine for upgrading forward, but keep the older
bundle if you might need to go back.

Each delta refreshes the graph-data image, so OSUS learns about the new
release once `updateService.yaml` is applied. Give it a minute, then check
the cluster sees the target before you ask for it:

```sh
# ===== RUN ON: THE CLUSTER (install side) =====
# z-stream: the channel already contains the target
oc adm upgrade                          # lists 4.21.36
oc adm upgrade --to=4.21.36

# new minor: move to the target minor's channel first
oc adm upgrade channel fast-4.22
oc adm upgrade                          # lists 4.22.19
oc adm upgrade --to=4.22.19
```

For a new minor, the cluster's current channel (`fast-4.21`) has no edge
into 4.22, so OSUS offers nothing until the channel changes. Use the same
channel the delta was mirrored from.

> **Mirrored with `graph: false`?** Then there is no OSUS and no
> recommended updates, so `--to` has nothing to select from. Name the
> payload by digest instead:
>
> ```sh
> DIGEST=$(oc adm release info -o 'jsonpath={.digest}{"\n"}' \
>   registry.airgap.local:8443/openshift/release-images:4.21.36-x86_64)
>
> oc adm upgrade --allow-explicit-upgrade \
>   --to-image registry.airgap.local:8443/openshift/release-images@${DIGEST}
> ```
>
> [Updating a cluster in a disconnected environment](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/disconnected_environments/updating-a-cluster-in-a-disconnected-environment)

Applying IDMS/ITMS reloads CRI-O without a reboot. The upgrade reboots every
node, so on a single-node cluster it is an outage. Schedule it.

---

## Keeping deltas working

Protect these on the connected bastion. Losing either converts the next
"small update" into a full re-mirror.

| Path | Loss means |
|---|---|
| `mirror-out/working-dir/.history/` | every future archive is full |
| `cache/` | re-download from upstream |

If the connected bastion is rebuilt, restore both before the next run.

**Recovering from a lost archive** — if an archive is destroyed in transit
and you need a full one regenerated, delete the history deliberately:

```sh
# ===== RUN ON: CONNECTED BASTION =====
rm -rf ${OCP_AIRGAP_ROOT}/mirror-out/working-dir/.history
./scripts/20-mirror-to-disk.sh          # full archive again
```

**Recovering a cache from archives** — if the cache is lost but you still
hold the tars:

```sh
# ===== RUN ON: CONNECTED BASTION =====
for a in ${OCP_AIRGAP_ROOT}/exports/*/mirror_*.tar; do
  tar xf "$a" -C ${OCP_AIRGAP_ROOT}/cache/.oc-mirror/.cache docker/
done
```

---

## Cadence

Plan one prep cycle per cluster upgrade, and treat "we need operator X" as
the same cost. In environments where transfers are scheduled rather than
on-demand, batch them: it is cheaper to mirror three operators you might
need than to arrange three transfer windows.

This is the argument for over-mirroring at
[chapter 2](02-plan-your-content.md) time.

Every retained version also costs disk, permanently — roughly 19 GiB in the
registry and again in each cache. Once you are running this loop regularly,
read [10-capacity-planning.md](10-capacity-planning.md) and decide a
retention policy before the registry decides one for you.
