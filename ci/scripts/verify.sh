#!/usr/bin/env bash
# VERIFY: proves the Plan artifact is exactly what was planned and approved, before Apply
# touches anything. Runs in the Apply action's pre_build phase with the CodeBuild role only.
#
# Checks: artifact checksums, manifest and plan-result hashes against the values Plan exported
# as pipeline variables (a channel outside the artifact bucket), environment and execution,
# plan age, source commit and fingerprint, every plan file's checksum (normal AND destroy
# plans), and that the plan files are exactly the manifest units.
# From CodePipeline history: a Plan of this execution succeeded, the baseline did not move
# since Plan, and the baseline never moves backwards.
#
# Required: ENV_PATH, PIPELINE_NAME, PIPELINE_EXECUTION_ID,
#           EXPECTED_MANIFEST_SHA256, EXPECTED_PLAN_RESULT_SHA256
# Optional: PLAN_ARTIFACT_NAME (PlanOutput), PLAN_ACTION_NAME, APPLY_ACTION_NAME,
#           SOURCE_ARTIFACT_NAME
# Writes:   ${CI_STATE}/verify.env  SAVED SOURCE_COMMIT DESTROY_REQUIRED CUR_BASE VERIFIED

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
env_defaults
require PIPELINE_NAME PIPELINE_EXECUTION_ID EXPECTED_MANIFEST_SHA256 EXPECTED_PLAN_RESULT_SHA256
rm -f "${CI_STATE}/verify.env"

# CodeBuild puts a secondary input artifact in the folder named by CODEBUILD_SRC_DIR_<ArtifactName>.
PV="CODEBUILD_SRC_DIR_${PLAN_ARTIFACT_NAME:-PlanOutput}"
[ -n "${!PV:-}" ] || die "input artifact ${PLAN_ARTIFACT_NAME:-PlanOutput} is not attached to this action"
export SAVED="${!PV}"
export WORK="${CI_TMP}/apply-work"
rm -rf "$WORK" && mkdir -p "$WORK"

# ---- 1. integrity of what was approved -----------------------------------------------------
[ "$(cat "$SAVED/env.txt")" = "$ENV_PATH" ] || die "plan artifact is for $(cat "$SAVED/env.txt"), not ${ENV_PATH}"
( cd "$SAVED" && sha256sum -c manifest.sha256 && sha256sum -c plan-result.sha256 && sha256sum -c plans.sha256 )
MANIFEST_SHA256=$(cut -d' ' -f1 "$SAVED/manifest.sha256")
PLAN_RESULT_SHA256=$(cut -d' ' -f1 "$SAVED/plan-result.sha256")
# The expected hashes travel as pipeline variables, so replacing files (and their .sha256)
# in the artifact bucket between Plan and Apply is detected.
[ "$MANIFEST_SHA256" = "$EXPECTED_MANIFEST_SHA256" ] \
  || die "manifest hash differs from the one Plan reported. Artifacts may have been altered or replaced."
[ "$PLAN_RESULT_SHA256" = "$EXPECTED_PLAN_RESULT_SHA256" ] \
  || die "plan-result hash differs from the one Plan reported. Artifacts may have been altered or replaced."
jq -e --arg e "$ENV_PATH" --arg x "$PIPELINE_EXECUTION_ID" \
  '.schema == 1 and .env_path == $e and .pipeline.execution_id == $x and .detection.status == "ok"' "$SAVED/manifest.json" >/dev/null \
  || die "manifest is not for this environment/execution"
jq -e --arg m "$MANIFEST_SHA256" '.manifest_sha256 == $m' "$SAVED/plan-result.json" >/dev/null \
  || die "plan-result does not belong to this manifest"

EXPIRES=$(jq -r '.expires_at' "$SAVED/plan-result.json")
[ "$(date -u +%s)" -lt "$(date -u -d "$EXPIRES" +%s)" ] || die "the plan expired at ${EXPIRES}. Retry the stage to re-plan."

SOURCE_COMMIT=$(jq -r '.source_commit' "$SAVED/plan-result.json")
DESTROY_REQUIRED=$(jq -r '.destroy_required' "$SAVED/plan-result.json")

# ---- 2. same working copy as Plan; fingerprint must match ---------------------------------
working_copy "$SOURCE_COMMIT"
[ "$(fingerprint "$SRC_ROOT")" = "$(cat "$SAVED/source.sha256")" ] || die "source fingerprint differs from the planned source"

# ---- 3. restore plans, verify EVERY plan file, prove planned == manifest ------------------
export PLAN_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-plans" DESTROY_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-destroy-plans"
rm -rf "$PLAN_OUT_DIR" "$DESTROY_OUT_DIR"
mkdir -p "$PLAN_OUT_DIR" "$DESTROY_OUT_DIR"
tar -xzf "${SAVED}/tg-plans.tar.gz" -C "$PLAN_OUT_DIR"
tar -xzf "${SAVED}/tg-destroy-plans.tar.gz" -C "$DESTROY_OUT_DIR"

python3 - <<'PY'
import json, os, sys, hashlib
E = os.environ['ENV_PATH'].strip('/')
saved = os.environ['SAVED']
man = json.load(open(os.path.join(saved, 'manifest.json')))
res = json.load(open(os.path.join(saved, 'plan-result.json')))

def die(m):
    sys.stderr.write('ERROR: %s\n' % m)
    sys.exit(1)

def sha(p):
    h = hashlib.sha256()
    with open(p, 'rb') as fh:
        for b in iter(lambda: fh.read(1 << 20), b''):
            h.update(b)
    return h.hexdigest()

def check(entries, root, expect_paths, label):
    if sorted(e['path'] for e in entries) != sorted(expect_paths):
        die('%s units in plan-result differ from the manifest' % label)
    found = set()
    for r, _, f in os.walk(root):
        if 'tfplan.tfplan' in f:
            found.add(os.path.relpath(r, root).replace('\\', '/'))
    want = {e['path'][len(E) + 1:] for e in entries}
    if found != want:
        die('%s plan files differ from the manifest. missing: %s, unexpected: %s' % (label, sorted(want - found), sorted(found - want)))
    for e in entries:
        if sha(os.path.join(root, e['path'][len(E) + 1:], 'tfplan.tfplan')) != e['plan_sha256']:
            die('plan file checksum mismatch for %s' % e['path'])

check(res['units'], os.environ['PLAN_OUT_DIR'], [u['path'] for u in man['units']], 'normal')
check(res['destroy_units'], os.environ['DESTROY_OUT_DIR'],
      [d['path'] for d in man['destroy_units'] if d['disposition'] == 'destroy-candidate'], 'destroy')
print('plan files verified against the manifest')
PY

# ---- 4. history: this plan's run order, and the baseline did not move since Plan -----------
# Apply completes the deployment (its success is the new baseline), so it protects the baseline.
pipeline_history "$WORK/history.env"
. "$WORK/history.env"
[ "$PLAN_OK" = "1" ] || die "no successful ${PLAN_ACTION_NAME} action in this execution"

CUR_BASE=""
if [ -n "$LAST_OK_EXECUTION" ]; then
  CUR_BASE=$(execution_commit "$LAST_OK_EXECUTION")
fi
MANIFEST_BASE=$(jq -r '.baseline.commit // ""' "$SAVED/manifest.json")
if [ "$(jq -r '.baseline.source // ""' "$SAVED/manifest.json")" = "override" ]; then
  # The override replaces the history on purpose (for example when the last successful run
  # deployed a commit that is not on this branch), so both checks use the override commit.
  echo "NOTE: Plan used BASELINE_OVERRIDE (${MANIFEST_BASE}); the history baseline (${CUR_BASE:-none}) is not used."
  CHECK_BASE="$MANIFEST_BASE"
else
  [ "$CUR_BASE" = "$MANIFEST_BASE" ] \
    || die "the baseline moved while this execution ran (Plan saw '${MANIFEST_BASE}', history now says '${CUR_BASE}'). Release the change again to re-plan."
  CHECK_BASE="$CUR_BASE"
fi
if [ -n "$CHECK_BASE" ]; then
  git -C "$SRC_ROOT" merge-base --is-ancestor "$CHECK_BASE" "$SOURCE_COMMIT" \
    || die "${SOURCE_COMMIT} is not a descendant of the baseline ${CHECK_BASE}. Refusing to move the baseline backwards."
fi

VERIFIED=1
save verify.env SAVED SOURCE_COMMIT DESTROY_REQUIRED CUR_BASE VERIFIED
echo "Verified the plan artifact for ${ENV_PATH} (manifest ${MANIFEST_SHA256})."
