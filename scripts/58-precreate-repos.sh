#!/usr/bin/env bash
# docs/06-push-to-registry.md -- "Pre-create repositories"
# Run on: REGISTRY HOST, before scripts/60-push-to-registry.sh
#
#   ./scripts/58-precreate-repos.sh            # create what is missing
#   DRY_RUN=true ./scripts/58-precreate-repos.sh   # only report
#
# Creates, in the mirror registry, every organization and repository the push
# of ${IMPORTS_DIR}/${EXPORT_TAG} is going to write to, one at a time, before
# the push starts.
#
# Why: the 405 METHOD NOT ALLOWED on "Requesting bearer token" is a race. A
# manifest list fans out into one copy per architecture, those copies run in
# parallel, and they compete to create a namespace / repository that does not
# exist yet (docs/troubleshooting.md). With everything already created there is
# nothing to race on.
#
# Where the list comes from: the archive itself. oc-mirror's archive carries
# the metadata of its local registry (docker/registry/v2/repositories/<path>),
# and <path> is exactly the destination path under docker://host:port/ when
# --max-nested-paths is not used. Listing a tar is a header walk (seconds),
# not an extraction. A cumulative cache lists every repository it has ever
# held, so a few may already exist or be retired: existing ones are skipped,
# and an extra empty repository is harmless.
#
# Override with REPO_LIST=<file> (one "namespace/repo[/more]" per line), for
# example built from a dry run's working-dir/dry-run/mapping.txt.
#
# How: the Quay API (v1), signed in with the same user the push uses, read at
# run time from ${MIRROR_PULL_SECRET}. Nothing is written to disk.
# Checked against mirror-registry 1.3.9 (Quay 3.8).

source "$(dirname "$0")/lib/common.sh"
load_env
require_vars IMPORTS_DIR EXPORT_TAG MIRROR_PULL_SECRET REGISTRY_HOST REGISTRY_PORT
require_cmds python3 tar

[[ "${USE_MAX_NESTED_PATHS:-false}" == "true" ]] \
  && die "USE_MAX_NESTED_PATHS=true flattens destination paths; this script does not model that."
[[ -f "${MIRROR_PULL_SECRET}" ]] || die "No auth file at ${MIRROR_PULL_SECRET}"

FROM_DIR="${IMPORTS_DIR}/${EXPORT_TAG}"
list="$(mktemp)"
trap 'rm -f "${list}"' EXIT

if [[ -n "${REPO_LIST:-}" ]]; then
  [[ -f "${REPO_LIST}" ]] || die "REPO_LIST=${REPO_LIST} does not exist"
  grep -v '^\s*\(#\|$\)' "${REPO_LIST}" | sort -u > "${list}"
  info "Repositories from ${REPO_LIST}"
else
  compgen -G "${FROM_DIR}/mirror_*.tar" >/dev/null || die "No mirror_*.tar in ${FROM_DIR}"
  info "Listing repositories in ${FROM_DIR}/mirror_*.tar (headers only)"
  for t in "${FROM_DIR}"/mirror_*.tar; do
    tar -tf "${t}"
  done | sed -n 's#^docker/registry/v2/repositories/\(.*\)/_\(manifests\|layers\)/.*#\1#p' \
       | sort -u > "${list}"
fi
(( $(wc -l < "${list}") > 0 )) || die "No repositories found."
info "$(wc -l < "${list}") destination repositories"

REG="$(registry_ref)" DRY_RUN="${DRY_RUN:-false}" CA="${REGISTRY_CA_PEM:-}" \
python3 -I - "${MIRROR_PULL_SECRET}" "${list}" <<'PY'
import base64, http.cookiejar, json, os, ssl, sys, urllib.error, urllib.request

authfile, listfile = sys.argv[1], sys.argv[2]
reg, dry = os.environ["REG"], os.environ["DRY_RUN"] == "true"
base = f"https://{reg}"

auths = json.load(open(authfile)).get("auths", {})
entry = auths.get(reg) or auths.get(reg.split(":")[0])
if not entry or "auth" not in entry:
    sys.exit(f"[FAIL]  No plain 'auth' entry for {reg} in the auth file")
user, _, pw = base64.b64decode(entry["auth"]).decode().partition(":")

ctx = ssl.create_default_context(cafile=os.environ["CA"] or None)
jar = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx),
                                 urllib.request.HTTPCookieProcessor(jar))
csrf = None

def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if csrf:
        req.add_header("X-CSRF-Token", csrf)
    try:
        with op.open(req, timeout=60) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"raw": raw[:200].decode(errors="replace")}

def refresh_csrf():
    global csrf
    st, js = call("GET", "/csrf_token")
    if st != 200 or "csrf_token" not in js:
        sys.exit(f"[FAIL]  GET /csrf_token -> {st}")
    csrf = js["csrf_token"]

refresh_csrf()
st, js = call("POST", "/api/v1/signin", {"username": user, "password": pw})
if st != 200 or not js.get("success"):
    sys.exit(f"[FAIL]  Quay sign-in as {user} -> {st} {js.get('message', '')}")
refresh_csrf()
print(f"[ OK ]  Signed in to Quay API at {reg} as {user}", file=sys.stderr)

repos = [l.strip() for l in open(listfile) if l.strip()]
namespaces = sorted({r.split("/", 1)[0] for r in repos})

made_ns = made_repo = have = failed = 0
for ns in namespaces:
    if ns == user:
        continue
    st, _ = call("GET", f"/api/v1/organization/{ns}")
    if st == 200:
        continue
    if dry:
        print(f"  would create organization {ns}", file=sys.stderr); made_ns += 1; continue
    st, js = call("POST", "/api/v1/organization/", {"name": ns})
    if st in (200, 201):
        print(f"  created organization {ns}", file=sys.stderr); made_ns += 1
    else:
        print(f"[WARN]  organization {ns}: {st} {js}", file=sys.stderr); failed += 1

for r in repos:
    ns, _, name = r.partition("/")
    if not name:
        continue
    st, _ = call("GET", f"/api/v1/repository/{ns}/{name}")
    if st == 200:
        have += 1
        continue
    if dry:
        print(f"  would create {r}", file=sys.stderr); made_repo += 1; continue
    st, js = call("POST", "/api/v1/repository",
                  {"namespace": ns, "repository": name, "visibility": "private",
                   "description": "Pre-created for oc-mirror (scripts/58-precreate-repos.sh)",
                   "repo_kind": "image"})
    if st in (200, 201):
        print(f"  created {r}", file=sys.stderr); made_repo += 1
    else:
        print(f"[WARN]  {r}: {st} {js}", file=sys.stderr); failed += 1

verb = "would create" if dry else "created"
print(f"[ OK ]  {have} already present; {verb} {made_ns} organizations, {made_repo} repositories; {failed} failed",
      file=sys.stderr)
sys.exit(1 if failed else 0)
PY
