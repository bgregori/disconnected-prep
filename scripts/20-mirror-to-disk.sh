#!/usr/bin/env bash
# docs/03-connected-mirror.md -- "Run the mirror"
# Run on: CONNECTED bastion
#
# Mirror-to-disk (m2d). Pulls everything named in the ImageSetConfiguration
# into tar archives under ${MIRROR_OUT}.
#
# ${MIRROR_OUT} is intentionally the SAME directory on every run. oc-mirror
# keeps its incremental history in ${MIRROR_OUT}/working-dir/.history/ and
# uses it to emit only new blobs on subsequent runs. Pointing at a fresh
# directory produces a full archive every time.
#
# oc-mirror deletes any pre-existing mirror_*.tar in ${MIRROR_OUT} before it
# starts. This script copies archives out to a dated export directory after
# each run so previous bundles survive.
#
# DELTA=true mirrors ${DELTA_IMAGESET_CONFIG} (scripts/12-compose-imageset.sh
# --delta) into ${DELTA_MIRROR_OUT} instead: a top-up of a few images that does
# not walk the whole cumulative configuration. See docs/09-day2-delta.md.
#
#   DELTA=true EXPORT_TAG=2026-11-25_topup-syft ./scripts/20-mirror-to-disk.sh

source "$(dirname "$0")/lib/common.sh"
load_env
require_vars OCP_AIRGAP_ROOT MIRROR_OUT CACHE_DIR IMAGESET_CONFIG RH_PULL_SECRET EXPORT_TAG
require_cmds oc-mirror
use_oc_mirror_umask

DELTA="${DELTA:-false}"
FULL_OUT="${MIRROR_OUT}"
if [[ "${DELTA}" == "true" ]]; then
  require_vars DELTA_IMAGESET_CONFIG DELTA_MIRROR_OUT
  IMAGESET_CONFIG="${DELTA_IMAGESET_CONFIG}"
  MIRROR_OUT="${DELTA_MIRROR_OUT}"
  [[ "${MIRROR_OUT}" != "${FULL_OUT}" ]] || die "DELTA_MIRROR_OUT must differ from MIRROR_OUT"
  info "DELTA top-up: ${IMAGESET_CONFIG} -> ${MIRROR_OUT}"
  # Platform or operator content in a delta would publish a release or a
  # filtered catalog over what the cluster already uses (12-compose-imageset.sh).
  if grep -qE '^  (platform|operators):' "${IMAGESET_CONFIG}" 2>/dev/null; then
    die "${IMAGESET_CONFIG} has platform or operators content; a delta carries additionalImages only."
  fi
fi

[[ -f "${IMAGESET_CONFIG}" ]] || die "No ImageSetConfiguration at ${IMAGESET_CONFIG} (see docs/02-plan-your-content.md)"
[[ -f "${RH_PULL_SECRET}"  ]] || die "No pull secret at ${RH_PULL_SECRET}"

# Never overwrite an export: one that was not transferred yet is lost, and
# one that was is no longer the record of what was transferred. (A stale
# EXPORT_TAG once sent a new run into the previous run's directory.)
if compgen -G "${EXPORTS_DIR}/${EXPORT_TAG}/mirror_*.tar" >/dev/null \
   && [[ "${OVERWRITE_EXPORT:-false}" != "true" ]]; then
  die "${EXPORTS_DIR}/${EXPORT_TAG} already holds an archive. Use a new EXPORT_TAG
       (EXPORT_TAG=<tag> $0), or OVERWRITE_EXPORT=true to replace it."
fi

run mkdir -p "${MIRROR_OUT}" "${CACHE_DIR}" "${EXPORTS_DIR}/${EXPORT_TAG}"
use_mirror_tmpdir

latest_history() {
  ls -1 "$1"/working-dir/.history/.history-* 2>/dev/null | sort | tail -1 || true
}

# A delta workspace starts from the full workspace's history, so its archive
# holds only blobs that no earlier archive carried -- the same contract as a
# differential full run: the registry host's cache supplies the rest.
if [[ "${DELTA}" == "true" ]]; then
  seed="$(latest_history "${FULL_OUT}")"
  if [[ -n "${seed}" ]]; then
    run mkdir -p "${MIRROR_OUT}/working-dir/.history"
    run cp -p "${seed}" "${MIRROR_OUT}/working-dir/.history/"
  else
    warn "No history in ${FULL_OUT}; the delta archive will carry complete images."
  fi
fi

# oc-mirror keeps a copy of every operator catalog digest it has ever pulled
# under working-dir/operator-catalogs/<catalog>/<digest>/ (catalog image plus
# one filtered catalog per configuration, ~3 GB for redhat-operator-index),
# never prunes them, and archives the whole working-dir on every run. With a
# floating catalog tag (:v4.22) each run that sees a republished index adds
# another copy: one stage8 archive was 41 GB for 5 GB of new images, 36 GB of
# it stale catalogs. Only the current run's catalog is needed downstream, and
# oc-mirror re-pulls it in about a minute.
CATDIR="${MIRROR_OUT}/working-dir/operator-catalogs"
if [[ "${PRUNE_CATALOG_WORKDIR:-true}" == "true" && -d "${CATDIR}" ]]; then
  info "Pruning cached operator catalogs ($(du -sh "${CATDIR}" | cut -f1)) so the archive carries only this run's."
  run rm -rf "${CATDIR}"
fi

# Judge by the history FILES, not by the directory. A dry run creates
# working-dir/ and an empty .history/ without recording anything, so a
# directory test reports the first real mirror as DIFFERENTIAL when it is a
# full one -- and anyone checking that their delta setup works is misled by
# exactly the line meant to tell them.
if compgen -G "${MIRROR_OUT}/working-dir/.history/.history-*" >/dev/null; then
  info "Incremental history found -- this run produces a DIFFERENTIAL archive."
else
  info "No history in ${MIRROR_OUT} -- this run produces a FULL archive."
fi

if compgen -G "${MIRROR_OUT}/mirror_*.tar" >/dev/null; then
  warn "oc-mirror will DELETE these archives from ${MIRROR_OUT} before starting:"
  ls -1sh "${MIRROR_OUT}"/mirror_*.tar >&2
  warn "They should already have been transferred. Previous exports under"
  warn "${EXPORTS_DIR}/ are not affected."
  confirm "Proceed?"
fi

# Long run. Keep it alive across a dropped SSH session.
advise_tmux

# Mirror-to-disk writes to oc-mirror's local cache, not to Quay, so the Quay 405
# problem that keeps the push at 1/1 does not apply here. M2D_* override the
# shared values for this step only; unset, they fall back to PARALLEL_*.
P_IMAGES="${M2D_PARALLEL_IMAGES:-${PARALLEL_IMAGES:-}}"
P_LAYERS="${M2D_PARALLEL_LAYERS:-${PARALLEL_LAYERS:-}}"
extra=()
[[ "${P_IMAGES}" ]] && extra+=(--parallel-images "${P_IMAGES}")
[[ "${P_LAYERS}" ]] && extra+=(--parallel-layers "${P_LAYERS}")
[[ "${STRICT_ARCHIVE:-false}" == "true" ]] && extra+=(--strict-archive)

info "Starting mirror-to-disk. Logs: ${MIRROR_OUT}/working-dir/logs/"
run oc-mirror --v2 \
  --config "${IMAGESET_CONFIG}" \
  --cache-dir "${CACHE_DIR}" \
  --authfile "${RH_PULL_SECRET}" \
  "${extra[@]}" \
  "file://${MIRROR_OUT}"

# Stage a dated, immutable copy for transport.
info "Staging archives to ${EXPORTS_DIR}/${EXPORT_TAG}/"
run cp -v "${MIRROR_OUT}"/mirror_*.tar "${EXPORTS_DIR}/${EXPORT_TAG}/"
run cp -v "${IMAGESET_CONFIG}" "${EXPORTS_DIR}/${EXPORT_TAG}/imageset-config.yaml"
# The config is created under the STIG umask, so the copy lands 0600 and the
# receiving side -- a different team, often a different account -- cannot
# read the record of what the archive contains.
run chmod 0644 "${EXPORTS_DIR}/${EXPORT_TAG}/imageset-config.yaml"

if [[ "${DELTA}" == "true" ]]; then
  # Marks the import for scripts/60-push-to-registry.sh: push with this
  # import's own (delta) configuration, and rename the generated IDMS/ITMS so
  # applying them adds to the cluster's mirror sets instead of replacing them.
  printf 'delta top-up of %s\n' "$(basename "${IMAGESET_CONFIG}")" > "${EXPORTS_DIR}/${EXPORT_TAG}/DELTA"
  run chmod 0644 "${EXPORTS_DIR}/${EXPORT_TAG}/DELTA"
  # Teach the full workspace what this delta shipped, so the next full run
  # does not archive the same blobs again.
  newest="$(latest_history "${MIRROR_OUT}")"
  if [[ -n "${newest}" ]]; then
    run mkdir -p "${FULL_OUT}/working-dir/.history"
    run cp -p "${newest}" "${FULL_OUT}/working-dir/.history/"
  fi
fi

ok "Mirror complete."
du -sh "${EXPORTS_DIR}/${EXPORT_TAG}" >&2
info "Next: ./scripts/30-package-transfer.sh"
