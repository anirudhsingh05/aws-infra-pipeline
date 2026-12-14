#!/usr/bin/env bash
# APPLY: applies the saved plans that verify.sh checked. Never decides what to change.
# Runs in the Apply action's build phase, after verify.sh in the same CodeBuild run.
#
# One Approval covers both steps below; the Plan showed both before it was approved.
#   1. changes   the normal saved plans that have changes, from the current commit.
#   2. destroys  the saved destroy plans of units removed from the repository, one unit at a
#                time, dependents first, from the BASELINE commit (the removed units only exist
#                there). Changes go first: a surviving unit that used a removed unit must drop
#                that dependency before the removed unit is destroyed.
# This action's SUCCESS completes the deployment: its commit becomes the new baseline.
#
# Required: ENV_PATH, TARGET_ROLE_ARN, TARGET_ACCOUNT_ID (only when there is work)
# Optional: TG_RUN_EXTRA_ARGS, RECORDS_BUCKET, RECORDS_KMS_KEY (audit copy of what was approved)
# Reads:    ${CI_STATE}/verify.env

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
env_defaults
[ -s "${CI_STATE}/verify.env" ] || die "verify.sh has not completed in this build"
. "${CI_STATE}/verify.env"
[ "${VERIFIED:-0}" = "1" ] || die "the plan artifact was not verified"
PLAN_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-plans"
DESTROY_OUT_DIR="${CODEBUILD_SRC_DIR}/tg-destroy-plans"

# Units whose saved plan has changes, and removed units in destroy order.
UNITS=$(jq -r '.units[] | select(.plan_result == "changes") | .path' "$SAVED/plan-result.json")
DESTROYS=""
if [ "$DESTROY_REQUIRED" = "true" ]; then
  DESTROYS=$(jq -r '.destroy_order[]' "$SAVED/manifest.json")
fi

if [ -z "$UNITS" ] && [ -z "$DESTROYS" ]; then
  echo "Nothing to apply or destroy for ${ENV_PATH}."
else
  assume_target_role tg-apply
fi

# ---- 1. changes ---------------------------------------------------------------------------
if [ -n "$UNITS" ]; then
  # Exact paths, no graph expansion. With --out-dir, Terragrunt picks each unit's saved plan.
  filters_for "$UNITS"
  ( cd "${SRC_ROOT}/${ENV_PATH}" \
    && terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" -- init -input=false \
    && terragrunt run --all "${FILTERS[@]}" "${EXTRA[@]}" --out-dir "$PLAN_OUT_DIR" -- apply -input=false -lock-timeout=5m )
  echo "Applied the approved plans for ${ENV_PATH}."
elif [ -n "$DESTROYS" ]; then
  echo "No unit has changes to apply."
fi

# ---- 2. destroys of removed units ---------------------------------------------------------
if [ -n "$DESTROYS" ]; then
  baseline_worktree "$(jq -r '.baseline.commit' "$SAVED/manifest.json")"
  while IFS= read -r u; do
    [ -n "$u" ] || continue
    DST=$(jq -r --arg u "$u" '.destroy_units[] | select(.path == $u) | .plan_result' "$SAVED/plan-result.json")
    if [ "$DST" != "changes" ]; then
      echo "skip ${u}: ${DST}"
      continue
    fi
    echo "Destroying ${u}"
    ( cd "${BASE_ROOT}/${u}" \
      && terragrunt run -- init -input=false \
      && terragrunt run -- apply -input=false -lock-timeout=5m "${DESTROY_OUT_DIR}/${u#"${ENV_PATH}"/}/tfplan.tfplan" )
  done <<< "$DESTROYS"
  echo "Destroyed the approved removed units for ${ENV_PATH}."
fi

# ---- 3. audit copy (optional) and the new baseline ----------------------------------------
if [ -n "${RECORDS_BUCKET:-}" ]; then
  # Back to the CodeBuild role: the records bucket is in the pipeline's own account.
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  require PIPELINE_EXECUTION_ID
  URI="s3://${RECORDS_BUCKET}/deployments/${ENV_NAME}/${PIPELINE_EXECUTION_ID}/"
  KMS_ARGS=(--sse aws:kms)
  [ -n "${RECORDS_KMS_KEY:-}" ] && KMS_ARGS+=(--sse-kms-key-id "$RECORDS_KMS_KEY")
  for f in manifest.json manifest.sha256 plan-result.json plan-result.sha256 plan.txt destroy-plan.txt; do
    aws s3 cp "$SAVED/$f" "${URI}${f}" "${KMS_ARGS[@]}" --only-show-errors
  done
  echo "Audit copy: ${URI}"
fi
echo "Baseline for ${ENV_NAME} becomes ${SOURCE_COMMIT} (was ${CUR_BASE:-none}) when this action succeeds."
