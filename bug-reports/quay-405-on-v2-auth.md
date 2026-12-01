# Quay returns 405 on `GET /v2/auth` during a large push

**Status:** reproduced on three independent clean builds. Root cause not
isolated. **Avoided** in a 519-image push at 4/4 by pre-creating every
repository first (see *Pre-created repositories at 4/4*, 2026-12-01). Filed here so the evidence is not lost; see *Open questions*
before sending this anywhere.

## Summary

During a large `oc-mirror` disk-to-mirror push into a `mirror-registry`
Quay, a small number of `GET /v2/auth` requests are answered `405 METHOD
NOT ALLOWED`. The client reports the failure as

```
error mirroring image registry.redhat.io/rhel9/support-tools:latest
  error: copying image 1/4 from manifest list: trying to reuse blob
  sha256:… at destination: Requesting bearer token:
  received unexpected HTTP status: 405 METHOD NOT ALLOWED
```

which reads as a TLS or credentials problem and is neither. The affected
images are reported as not mirrored; re-running the push copies them
successfully.

## Environment

| | |
|---|---|
| Quay | `registry.redhat.io/quay/quay-rhel8:v3.8.12` (via `mirror-registry` 1.3.9) |
| Host | RHEL 9.6, FIPS enabled, SELinux enforcing, STIG-hardened |
| Client | `oc-mirror` v2, `4.21.0-202609221210.p2.g4b703bb` |
| Content | OpenShift 4.21.34 payload, 2 operators, 3 additional images (203 total) |
| Storage | rootless podman, graphroot relocated to a dedicated volume |

## Observed

Verbatim, from `podman logs quay-app`:

```
gunicorn-registry stdout | 2026-10-09 21:11:54,884 [179] [INFO] [gunicorn.access]
169.254.1.2 - init [09/Oct/2026:21:11:54 +0000]
"GET /v2/auth?account=init&scope=repository%3Aopenshift4%2Fose-must-gather%3Apull%2Cpush
&service=registry.ocp.sandbox972.opentlc.com%3A8443 HTTP/1.1" 405 87 "-" "oc-mirror"
```

Across one full push:

- **4 × `405`** against **1,644 × `200`** on the same endpoint
- every `405` carried `scope=repository:<ns>/<repo>:pull,push`
- all were confined to `openshift4/ose-must-gather` and `rhel9/support-tools`
- both are **multi-architecture manifest lists** (`copying image 1/4 from
  manifest list`), and both were being pushed into namespaces that did not
  previously exist
- the 192 release images and 8 operator images, in namespaces created
  earlier in the same run, never saw a `405`
- **no traceback or application error** accompanies the `405` — it appears
  to come from routing, not from handler code

Reproduced on three separate freshly provisioned environments, always on
the first push, always on the same class of image.

## A fourth run contradicts the namespace correlation

A later push on a fresh build produced `405`s with these scopes:

```
 10  scope=repository:openshift/release:pull,push
  2  scope=repository:compliance/openshift-compliance-content-rhel8:pull,push
  2  scope=repository:rhel9/support-tools:pull,push
```

`openshift/release` is created early and used by all 192 release images,
which all succeeded. So the failures are **not** confined to namespaces
being created for the first time, and the earlier correlation was an
artefact of which images happened to be in flight. What survives is:

- the endpoint is always `GET /v2/auth`, always `pull,push` scope
- the proportion is small and the same requests succeed either side
- `oc-mirror` sometimes absorbs it (192/192 release images passed despite
  10 failures against that namespace) and sometimes surfaces it as a
  failed image
- it happens under concurrent push load and not otherwise

That points away from namespace creation and towards the `/v2/` blueprint,
or that route, being transiently unavailable under load.

## Serialising the push eliminates it

A fifth run, on a fresh environment, pushed the identical 203-image
payload with `--parallel-images 1 --parallel-layers 1`:

```
✓ 192 / 192 release images mirrored successfully
✓ 8 / 8 operator images mirrored successfully
✓ 3 / 3 additional images mirrored successfully
mirror time: 22m52s
```

**Zero `405`s**, against 2–10 on every one of the four concurrent pushes
before it. Wall clock went from ~21m to 22m53s — about 8%.

That is the strongest evidence in this report. Concurrency is necessary to
trigger the fault, and no other variable changed: same payload, same
oc-mirror build, same Quay version, same host shape, same hardening.

## Pre-created repositories at 4/4: zero 405s (2026-12-01)

A sixth run tested the hypothesis that the 405s which turn into **failed
images** are the ones on repositories being created during the push, and
that pre-creating every repository lets the push run concurrently.

| | |
|---|---|
| Quay | `quay-rhel8:v3.8.12` (mirror-registry 1.3.x), the same version as above |
| Host | RHEL 9.8, FIPS enabled, SELinux enforcing, STIG-hardened, t3.large |
| Client | `oc-mirror` v2, `4.22.0-202611031655.p2.g7860a5e` |
| Content | OpenShift 4.22.22 payload + 23 operator packages from two catalogs + 23 additional images: **519 images**, 116 GB archive |
| Pre-create | `PRECREATE_REPOS=true`: `58-precreate-repos.sh` created all **290** destination repositories (and their organizations) serially through the Quay API, in about 35 s |
| Push | `--parallel-images 4 --parallel-layers 4` |

Result, from `podman logs --since <push start> quay-app`:

```
GET /v2/auth   5036 requests   5036 x 200   0 x 405
any 405 anywhere in the Quay log during the push: 0

✓ 193 / 193 release images mirrored successfully
✓ 303 / 303 operator images mirrored successfully
✓ 23 / 23 additional images mirrored successfully
```

No `mirroring_errors_*.txt` was written and `60-push-to-registry.sh` did not
trigger its automatic retry. Every earlier concurrent push (four runs, at
4/5) had 2-10 405s.

Timing: archive extraction 32 min (independent of parallelism), copy 75 min
for ~116 GB (~26 MB/s). The 1/1 run above copied ~29 GB in 22m53s
(~21 MB/s), so 4/4 is roughly 20-25 % faster in the copy phase on this
host; the 2-vCPU registry host is the likely limit, not the client.

What this does and does not show:

- It supports the reading that ties *failed images* to repository creation:
  with nothing left to create, the concurrent push had no failures at all,
  and in this run no 405s either.
- It does not explain the fourth run's 405s against the long-existing
  `openshift/release` (those were absorbed; no image failed). One clean run
  is not proof that 405s cannot occur on existing repositories under load.
- Practical answer to open question 4: pre-create, then push concurrently.
  Keep the automatic retry as the safety net and re-run this measurement on
  later pushes before changing the default from 1/1.

## Not reproducible by

Eight concurrent `GET /v2/auth` requests for a brand-new namespace scope,
issued directly with `curl`, returned `200` eight times out of eight. The
same against an existing namespace also returned `200` eight times. So
concurrent token requests alone do not trigger it; a concurrent push
appears to be required.

## Impact

The push exits non-zero and the summary reports the images as unmirrored.
On an airgapped build this is a multi-hour feedback loop: a retry
re-extracts the entire archive (29 GB here, ~11 minutes) before reaching
anything it can skip.

## Workaround

Re-run the push. The same images succeed on the second attempt.

## Open questions

1. Why `405` rather than `401`/`500`? In a Flask/Werkzeug application a
   `405` normally means the URL matched a rule whose method set excludes
   the request method — which would suggest the `/v2/` blueprint, or that
   route, was briefly not registered or disabled, rather than anything
   specific to namespaces.
2. Does Quay disable the `/v2/` blueprint transiently — under load, during
   a read-only window, or while a worker initialises?
3. Is the namespace-creation correlation causal, or an artefact of those
   images being pushed last and being the only multi-arch ones?
4. Does `--parallel-images 1` for a first push avoid it? Cheaper than a
   retry if so.
5. Is this fixed in a Quay newer than 3.8.12? `mirror-registry` 1.3.9
   pins an old Quay; the bug may not exist upstream.

Answering (2) and (5) would decide whether this is worth filing against
Quay at all.
