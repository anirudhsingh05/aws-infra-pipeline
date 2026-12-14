#!/usr/bin/env bash
# PLAN: plans exactly the units in manifest.json with the target account role.
# Runs in the Plan action's build phase, after resolve.sh in the same CodeBuild run.
#
# Normal plans run from the current commit. Units removed from the repository get destroy
# plans from the BASELINE commit (the configuration that is actually deployed). Nothing is
# applied or destroyed here. Every saved plan file is hashed into plan-result.json.
#
# Required: ENV_PATH, TARGET_ROLE_ARN, TARGET_ACCOUNT_ID
# Optional: MAX_PLAN_AGE_HOURS (24), TG_RUN_EXTRA_ARGS
# Reads:    ${PLAN_DIR}/manifest.json, ${CI_STATE}/resolve.env
# Writes:   ${PLAN_DIR}/plan-result.json, plan-result.sha256, plan.txt, destroy-plan.txt,
#           tg-plans.tar.gz, tg-destroy-plans.tar.gz, plans.sha256, source.sha256
#           ${CI_STATE}/plan.env  PLAN_RESULT_SHA256 APPLY_REQUIRED DESTROY_REQUIRED

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
env_defaults
[ -s "${CI_STATE}/resolve.env" ] || die "resolve.sh has not completed in this build"
. "${CI_STATE}/resolve.env"
export MANIFEST_SHA256
[ "$(cut -d' ' -f1 "$PLAN_DIR/manifest.sha256")" = "$MANIFEST_SHA256" ] || die "manifest.json changed after resolve"
rm -f "${CI_STATE}/plan.env"

export PLAN_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-plans" JSON_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-plans-json"
export DESTROY_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-destroy-plans" DESTROY_JSON_DIR="${CODEBUILD_SRC_DIR}/tg-destroy-plans-json"
rm -rf "$PLAN_OUT_DIR" "$JSON_OUT_DIR" "$DESTROY_OUT_DIR" "$DESTROY_JSON_DIR"
mkdir -p "$PLAN_OUT_DIR" "$JSON_OUT_DIR" "$DESTROY_OUT_DIR" "$DESTROY_JSON_DIR"

# Fingerprint the working copy BEFORE any init writes into it. Apply recomputes it.
fingerprint "$SRC_ROOT" > "$PLAN_DIR/source.sha256"

assume_target_role tg-plan
echo "Planning ${UNIT_COUNT} unit(s) and ${DESTROY_COUNT} removal(s) of ${ENV_PATH}"

# ---- normal plans -------------------------------------------------------------------------
UNITS=$(jq -r '.units[].path' "$PLAN_DIR/manifest.json")
: > "$PLAN_DIR/plan.txt"
if [ -n "$UNITS" ]; then
  filters_for "$UNITS"
  cd "${SRC_ROOT}/${ENV_PATH}"
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" -- init -input=false
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" --out-dir "$PLAN_OUT_DIR" --json-out-dir "$JSON_OUT_DIR" -- plan -input=false -lock-timeout=5m
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" --out-dir "$PLAN_OUT_DIR" -- show -no-color | tee "$PLAN_DIR/plan.txt"
else
  echo "No units selected; nothing to plan." | tee "$PLAN_DIR/plan.txt"
fi

# ---- destroy plans for units removed from the repository, from the BASELINE revision ------
DESTROY=$(jq -r '.destroy_units[] | select(.disposition == "destroy-candidate") | .path' "$PLAN_DIR/manifest.json")
: > "$PLAN_DIR/destroy-plan.txt"
if [ -n "$DESTROY" ]; then
  baseline_worktree "$(jq -r '.baseline.commit' "$PLAN_DIR/manifest.json")"
  filters_for "$DESTROY"
  cd "${BASE_ROOT}/${ENV_PATH}"
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" -- init -input=false
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" --out-dir "$DESTROY_OUT_DIR" --json-out-dir "$DESTROY_JSON_DIR" -- plan -destroy -input=false -lock-timeout=5m
  terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" --out-dir "$DESTROY_OUT_DIR" -- show -no-color | tee "$PLAN_DIR/destroy-plan.txt"
fi

# Mocks are only allowed for init/validate in this repository; a mock in a plan means a
# dependency was not applied yet.
if grep -q 'mock-' "$PLAN_DIR/plan.txt" "$PLAN_DIR/destroy-plan.txt"; then
  die "a 'mock-' value appears in a plan. A dependency has not been applied yet."
fi
redact "$PLAN_DIR/plan.txt"
redact "$PLAN_DIR/destroy-plan.txt"

# ---- classify, hash every plan file, write plan-result.json ------------------------------
python3 - <<'PY'
import json, os, sys, hashlib, datetime

E = os.environ['ENV_PATH'].strip('/')
PD = os.environ['PLAN_DIR']
man = json.load(open(os.path.join(PD, 'manifest.json')))

def die(m):
    sys.stderr.write('ERROR: %s\n' % m)
    sys.exit(1)

def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as fh:
        for b in iter(lambda: fh.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()

def collect(units, plan_dir, json_dir, label):
    out, found = [], set()
    for root, _, files in os.walk(plan_dir):
        if 'tfplan.tfplan' in files:
            found.add(os.path.relpath(root, plan_dir).replace('\\', '/'))
    want = {u[len(E) + 1:] for u in units}
    if found != want:
        die('%s plan files do not match the manifest. missing: %s; unexpected: %s' % (label, sorted(want - found), sorted(found - want)))
    for u in units:
        rel = u[len(E) + 1:]
        jp = os.path.join(json_dir, rel, 'tfplan.json')
        if not os.path.exists(jp):
            die('missing JSON plan for %s' % u)
        rc = json.load(open(jp)).get('resource_changes') or []
        counts = {'add': 0, 'change': 0, 'destroy': 0, 'replace': 0}
        for r in rc:
            a = r['change']['actions']
            if a == ['no-op'] or a == ['read']:
                continue
            if 'delete' in a and 'create' in a:
                counts['replace'] += 1
            elif 'create' in a:
                counts['add'] += 1
            elif 'delete' in a:
                counts['destroy'] += 1
            elif 'update' in a:
                counts['change'] += 1
        changed = sum(counts.values()) > 0
        out.append({'path': u, 'plan_result': 'changes' if changed else 'no-changes', 'counts': counts,
                    'plan_file': rel + '/tfplan.tfplan',
                    'plan_sha256': sha(os.path.join(plan_dir, rel, 'tfplan.tfplan'))})
    return out

units = [u['path'] for u in man['units']]
d_units = [d['path'] for d in man['destroy_units'] if d['disposition'] == 'destroy-candidate']
res_units = collect(units, os.environ['PLAN_OUT_DIR'], os.environ['JSON_OUT_DIR'], 'normal') if units else []
res_destroy = collect(d_units, os.environ['DESTROY_OUT_DIR'], os.environ['DESTROY_JSON_DIR'], 'destroy') if d_units else []
for d in res_destroy:   # an empty destroy plan means there is no state to destroy
    if d['plan_result'] == 'no-changes':
        d['plan_result'] = 'no-state'

now = datetime.datetime.now(datetime.timezone.utc)
age = int(os.environ.get('MAX_PLAN_AGE_HOURS', '24'))
result = {
    'schema': 1,
    'environment': man['environment'],
    'execution_id': man['pipeline']['execution_id'],
    'manifest_sha256': os.environ['MANIFEST_SHA256'],
    'source_commit': man['source']['commit'],
    'created_at': now.strftime('%Y-%m-%dT%H:%M:%SZ'),
    'expires_at': (now + datetime.timedelta(hours=age)).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'units': res_units,
    'destroy_units': res_destroy,
    'apply_required': any(u['plan_result'] == 'changes' for u in res_units),
    'destroy_required': any(d['plan_result'] == 'changes' for d in res_destroy),
}
with open(os.path.join(PD, 'plan-result.json'), 'w') as fh:
    json.dump(result, fh, indent=2, sort_keys=True)
    fh.write('\n')
print('apply_required=%s destroy_required=%s' % (result['apply_required'], result['destroy_required']))
PY

# ---- package and checksum ---------------------------------------------------------------
( cd "$PLAN_OUT_DIR" && tar -czf "${PLAN_DIR}/tg-plans.tar.gz" . )
( cd "$DESTROY_OUT_DIR" && tar -czf "${PLAN_DIR}/tg-destroy-plans.tar.gz" . )
( cd "$PLAN_DIR" && sha256sum plan-result.json > plan-result.sha256 && sha256sum tg-plans.tar.gz tg-destroy-plans.tar.gz > plans.sha256 )

PLAN_RESULT_SHA256=$(cut -d' ' -f1 "$PLAN_DIR/plan-result.sha256")
APPLY_REQUIRED=$(jq -r '.apply_required' "$PLAN_DIR/plan-result.json")
DESTROY_REQUIRED=$(jq -r '.destroy_required' "$PLAN_DIR/plan-result.json")
save plan.env PLAN_RESULT_SHA256 APPLY_REQUIRED DESTROY_REQUIRED
echo "Plan complete. manifest=${MANIFEST_SHA256} plan-result=${PLAN_RESULT_SHA256} apply_required=${APPLY_REQUIRED} destroy_required=${DESTROY_REQUIRED}"
