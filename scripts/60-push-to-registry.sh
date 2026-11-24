#!/usr/bin/env bash
# docs/06-push-to-registry.md
# Run on: REGISTRY HOST
#
# Disk-to-mirror (d2m). Unpacks the transferred archive and pushes its
# contents into the local Quay.
#
# This step also generates the cluster manifests (IDMS, ITMS, CatalogSource,
# ClusterCatalog, signature ConfigMaps). They are written to the --from
# path, i.e. ${IMPORTS_DIR}/${EXPORT_TAG}/working-dir/cluster-resources/.
# Those files are the main artifact the install side consumes -- see
# docs/08-handoff.md.
#
# --config is required even for d2m; it selects which subset of the archive
# to publish.

source "$(dirname "$0")/lib/common.sh"
load_env
require_vars IMPORTS_DIR EXPORT_TAG CACHE_DIR MIRROR_PULL_SECRET REGISTRY_HOST REGISTRY_PORT
require_cmds oc-mirror

FROM_DIR="$(cd "${IMPORTS_DIR}/${EXPORT_TAG}" 2>/dev/null && pwd)" \
  || die "No import at ${IMPORTS_DIR}/${EXPORT_TAG}"

compgen -G "${FROM_DIR}/mirror_*.tar" >/dev/null \
  || die "No mirror_*.tar in ${FROM_DIR}"

# A delta top-up (20-mirror-to-disk.sh with DELTA=true) is pushed with its own
# configuration, never the full one: the full one would walk every image again.
DELTA_IMPORT=false
if [[ -f "${FROM_DIR}/DELTA" ]]; then
  DELTA_IMPORT=true
  CFG="${FROM_DIR}/imageset-config.yaml"
  [[ -f "${CFG}" ]] || die "Delta import without ${CFG}"
  info "DELTA import: $(cat "${FROM_DIR}/DELTA")"
else
  CFG="${IMAGESET_CONFIG}"
  [[ -f "${CFG}" ]] || CFG="${FROM_DIR}/imageset-config.yaml"
  [[ -f "${CFG}" ]] || die "No ImageSetConfiguration found (checked ${IMAGESET_CONFIG} and ${FROM_DIR})"
fi
info "Using ImageSetConfiguration: ${CFG}"

# Integrity first. A truncated archive fails hours into the push.
#
# This hashes the whole archive, which takes minutes on a small host (~5 min
# for 29 GB on 2 vCPU). The push is resumable and you may well run it more
# than once -- set SKIP_CHECKSUM=true on a retry once the first run has
# already verified the same files.
VERIFIED_MARKER="${FROM_DIR}/.checksum-verified"

if [[ "${SKIP_CHECKSUM:-false}" == "true" ]]; then
  warn "SKIP_CHECKSUM=true -- not verifying archive integrity."
elif [[ -f "${VERIFIED_MARKER}" ]]; then
  ok "Archive already verified on $(cat "${VERIFIED_MARKER}") -- skipping re-check."
  info "  Delete ${VERIFIED_MARKER} to force re-verification."
elif [[ -f "${FROM_DIR}/SHA256SUMS" ]]; then
  info "Verifying transfer integrity (minutes for a large archive)"
  run_sh "cd '${FROM_DIR}' && sha256sum -c SHA256SUMS --quiet" \
    || die "Checksum mismatch. Re-transfer before proceeding."
  date -u +%Y-%m-%dT%H:%M:%SZ > "${VERIFIED_MARKER}" 2>/dev/null || true
  ok "Archive integrity verified"
else
  warn "No SHA256SUMS in ${FROM_DIR} -- skipping integrity check."
fi

require_space "${CACHE_DIR}" "${MIN_CACHE_GB:-150}"
run mkdir -p "${CACHE_DIR}"
use_mirror_tmpdir

extra=()
[[ "${PARALLEL_IMAGES:-}" ]] && extra+=(--parallel-images "${PARALLEL_IMAGES}")
[[ "${PARALLEL_LAYERS:-}" ]] && extra+=(--parallel-layers "${PARALLEL_LAYERS}")
[[ "${USE_MAX_NESTED_PATHS:-false}" == "true" ]] && extra+=(--max-nested-paths "${MAX_NESTED_PATHS:-2}")

advise_tmux push

# Create every destination organization and repository first, one at a time,
# so the parallel per-architecture copies of a manifest list have nothing to
# race on (the 405 below). Best effort: on failure the push still creates
# repositories itself, as it always did.
if [[ "${PRECREATE_REPOS:-false}" == "true" ]]; then
  "$(dirname "$0")/58-precreate-repos.sh" \
    || warn "Pre-creating repositories failed; continuing (the push creates them itself)."
fi

info "Pushing to docker://$(registry_ref)"
# umask relaxed: oc-mirror writes cluster-resources that other accounts read.
#
# A partial failure (some images copied, some not) exits non-zero but still
# generates the cluster resources. Capture the status rather than letting
# `set -e` abort here -- otherwise the run dies silently and you never learn
# how much succeeded or which images failed.
push_once() {
  run_sh "umask 0022 && oc-mirror --v2 \
  --config '${CFG}' \
  --from 'file://${FROM_DIR}' \
  --cache-dir '${CACHE_DIR}' \
  --authfile '${MIRROR_PULL_SECRET}' \
  ${extra[*]} \
  docker://$(registry_ref)"
}

# Never fails: with no error file `ls` exits 2, and under pipefail the
# caller's `errlog=$(latest_errlog)` would end the script before it reports
# why the push failed.
latest_errlog() {
  ls -t "${FROM_DIR}/working-dir/logs/mirroring_errors_"*.txt 2>/dev/null | head -1 || true
}

# Every error line is a 405 on a bearer-token request?
#
# Observed on three separate clean builds: the FIRST push of a multi-arch
# manifest list into a namespace that does not exist yet fails with
#
#   trying to reuse blob ... at destination: Requesting bearer token:
#   received unexpected HTTP status: 405 METHOD NOT ALLOWED
#
# A manifest list fans out into one copy per architecture, those run in
# parallel, and they race to create the namespace. Quay answers one of the
# concurrent token requests 405. It is not transient -- it reproduces -- but
# it is self-correcting: on a second run the namespace exists and the same
# images go through. Four failures in 1,644 token requests, all confined to
# the two namespaces being created for the first time.
only_405_failures() {
  local log="$1"
  [[ -s "${log}" ]] || return 1
  ! grep -qv '405 METHOD NOT ALLOWED' "${log}"
}

rc=0
push_once || rc=$?

if (( rc != 0 )) && only_405_failures "$(latest_errlog)"; then
  echo >&2
  warn "Every failure was a 405 on a bearer-token request -- the namespace race."
  warn "Retrying once; the namespaces now exist, so these images should go through."
  rc=0
  push_once || rc=$?
fi

echo >&2
if (( rc != 0 )); then
  warn "oc-mirror exited ${rc}: not every image was mirrored."
  errlog=$(latest_errlog)
  if [[ -n "${errlog}" ]]; then
    warn "Failed images (${errlog}):"
    sed -e 's/^/    /' -e 's/\(.\{150\}\).*/\1.../' "${errlog}" >&2
  fi
  cat >&2 <<EOF

  A 405 namespace race is retried automatically, so these are different --
  read the error file above rather than assuming. Re-running is still the
  first move: the push resumes and already-pushed images are skipped. Note
  that it re-extracts the archive first, so a retry is minutes, not seconds.

      PARALLEL_IMAGES=2 PARALLEL_LAYERS=2 SKIP_CHECKSUM=true $0

  Lower parallelism is the remedy when the SAME image fails twice.
  Multi-architecture images (manifest lists) are mirrored one architecture at
  a time; a failure on one of them fails the whole image.
EOF
fi

CR="${FROM_DIR}/working-dir/cluster-resources"

# oc-mirror names its mirror sets idms-generic-0, itms-generic-0, ... in every
# run. Applied as generated, a delta's set REPLACES the cumulative one of the
# same name and the cluster loses every other mirror entry. Suffix the names
# with the tag so the delta's sets are added beside the existing ones.
if [[ "${DELTA_IMPORT}" == "true" && -d "${CR}" ]]; then
  slug="$(printf '%s' "${EXPORT_TAG}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed 's/^-*//; s/-*$//')"
  for f in "${CR}"/idms-*.yaml "${CR}"/itms-*.yaml; do
    [[ -f "${f}" ]] || continue
    grep -q -- "-${slug}\$" "${f}" && continue
    run sed -i -E "s/^(  name: (idms|itms)-[a-z]+-[0-9]+)\$/\1-${slug}/" "${f}"
  done
  info "Delta mirror sets renamed with suffix -${slug}:"
  grep -h '^  name:' "${CR}"/idms-*.yaml "${CR}"/itms-*.yaml 2>/dev/null | sed 's/^/    /' >&2 || true
fi

if [[ -d "${CR}" ]] && [[ -n "$(ls -A "${CR}" 2>/dev/null)" ]]; then
  ok "Cluster resources generated:"
  ls -1 "${CR}" >&2
else
  warn "Expected cluster-resources at ${CR} but none were generated."
fi

(( rc == 0 )) || die "Push incomplete. Resolve the failures above before handing off."

info "Next: ./scripts/70-extract-installer.sh, then ./scripts/80-verify-mirror.sh"
