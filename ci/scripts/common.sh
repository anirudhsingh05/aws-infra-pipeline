#!/usr/bin/env bash
# Shared helpers for the change-aware pipeline scripts. Source it, do not run it:
#   . "$(dirname "${BASH_SOURCE[0]}")/common.sh"
#
# Pipeline shape (one pipeline per environment, every step its own stage), unchanged:
#   Source -> Plan -> Approval -> Apply
# Plan plans the changed units AND destroy plans for removed units; the one Approval covers
# both; Apply applies the changes, then the destroys.
#
# Every script runs as its own bash process. Values that a later phase or the buildspec
# needs are written to ${CI_STATE}/*.env (KEY=value lines) and sourced from there.

set -euo pipefail
export TF_IN_AUTOMATION=true TG_NON_INTERACTIVE=true

# Fixed locations shared by the phases of one CodeBuild run (CI_TMP only for local runs).
CI_TMP="${CI_TMP:-/tmp}"
export SRC_ROOT="${CI_TMP}/src"        # URL-free copy of the checkout (current commit)
export BASE_ROOT="${CI_TMP}/base"      # git worktree of the baseline commit, when needed
export CI_STATE="${CI_TMP}/ci-state"   # KEY=value files handed from one phase to the next
export PLAN_DIR="${CODEBUILD_SRC_DIR:-$PWD}/plan-output"   # the Plan action's output artifact
mkdir -p "$CI_STATE"

# Terragrunt concurrency and a shared provider cache, as in the original buildspecs.
# Without the cap every unit starts its own provider process at once and the handshakes
# time out. Do NOT also set TF_PLUGIN_CACHE_DIR; the provider cache server conflicts with it.
export TG_PARALLELISM="${TG_PARALLELISM:-4}"
export TG_PROVIDER_CACHE="${TG_PROVIDER_CACHE:-1}"
export TG_PROVIDER_CACHE_DIR="${TG_PROVIDER_CACHE_DIR:-${CI_TMP}/tf-provider-cache}"
mkdir -p "$TG_PROVIDER_CACHE_DIR"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# require VAR...   every named variable must be set and non-empty
require() {
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || die "${v} is required"
  done
}

# Defaults shared by every action of the pipeline. The names are CodePipeline ACTION names.
env_defaults() {
  require ENV_PATH
  export ENV_PATH="${ENV_PATH%/}"
  export ENV_NAME="${ENV_NAME:-$(basename "$ENV_PATH")}"
  export PLAN_ACTION_NAME="${PLAN_ACTION_NAME:-Plan}"
  export APPLY_ACTION_NAME="${APPLY_ACTION_NAME:-Apply}"
  export SOURCE_ARTIFACT_NAME="${SOURCE_ARTIFACT_NAME:-SourceOutput}"
}

# pipeline_history OUT_FILE
# Reads this pipeline's action history and writes KEY=value lines to OUT_FILE:
#   LAST_OK_EXECUTION  the current BASELINE: newest OTHER execution whose deployment completed
#   SUSPECT_APPLY      other executions with an Abandoned/InProgress apply after that baseline
#   PLAN_OK, APPLY_OK  THIS execution: a Plan succeeded / an Apply succeeded after the latest Plan
#
# An execution's deployment is complete when its Apply succeeded after a successful Plan
# (Apply applies the changes AND the destroys). Runs from before this change count too:
# their successful Apply applied every unit of their commit.
# Requires one pipeline per environment: actions are matched by name, not by stage.
pipeline_history() {
  require PIPELINE_NAME PIPELINE_EXECUTION_ID
  local actions
  actions="$(dirname "$1")/actions.json"
  aws codepipeline list-action-executions --pipeline-name "$PIPELINE_NAME" --output json > "$actions" \
    || die "could not read the execution history of ${PIPELINE_NAME} (permissions, name, or API failure). Refusing to guess."
  python3 - "$actions" <<'PY' > "$1"
import json, os, sys, datetime, collections

def ts(v):
    if isinstance(v, (int, float)):
        return float(v)
    return datetime.datetime.fromisoformat(str(v).replace('Z', '+00:00')).timestamp()

PLAN, APPLY = os.environ['PLAN_ACTION_NAME'], os.environ['APPLY_ACTION_NAME']
me = os.environ['PIPELINE_EXECUTION_ID']
rows = json.load(open(sys.argv[1])).get('actionExecutionDetails') or []
by_exec = collections.defaultdict(list)
for x in rows:
    by_exec[x['pipelineExecutionId']].append(x)

def succeeded(xs, name, after=None, before=None):
    return [x for x in xs if x['actionName'] == name and x['status'] == 'Succeeded'
            and (after is None or ts(x['startTime']) > after)
            and (before is None or ts(x['startTime']) <= before)]

def completed_at(xs):
    """Start time of the Apply that completed this execution's deployment, or None."""
    applies = succeeded(xs, APPLY)
    if not applies:
        return None
    a = max(ts(x['startTime']) for x in applies)
    return a if succeeded(xs, PLAN, before=a) else None

done = [(t, e) for e, xs in by_exec.items() if e != me for t in [completed_at(xs)] if t is not None]
last_t, last = max(done) if done else (0, '')
print('LAST_OK_EXECUTION=%s' % last)

# An apply that another execution abandoned after the last good baseline may have left a
# partial apply. Failed is fine (it is the known recovery case); Abandoned/InProgress is not.
sus = {x['pipelineExecutionId'] for x in rows
       if x['pipelineExecutionId'] != me and x['actionName'] == APPLY
       and x['status'] in ('Abandoned', 'InProgress') and ts(x['startTime']) > last_t}
print('SUSPECT_APPLY=%s' % ','.join(sorted(sus)))

mine = by_exec.get(me, [])
plans = succeeded(mine, PLAN)
t = max(ts(x['startTime']) for x in plans) if plans else None
print('PLAN_OK=%s' % ('1' if t is not None else '0'))
print('APPLY_OK=%s' % ('1' if t is not None and succeeded(mine, APPLY, after=t) else '0'))
PY
}

# save FILE VAR...   append VAR=value lines to ${CI_STATE}/FILE
save() {
  local f="${CI_STATE}/$1" v
  shift
  for v in "$@"; do
    printf '%s=%s\n' "$v" "${!v:-}" >> "$f"
  done
}

# working_copy COMMIT
# CodeBuild's full-clone path contains '.amazonaws.com', which go-getter mistakes for an
# S3 URL in ${get_repo_root()} module sources. Work on a copy under /tmp instead.
working_copy() {
  rm -rf "$SRC_ROOT" "$BASE_ROOT"
  mkdir -p "$SRC_ROOT"
  cp -a "${CODEBUILD_SRC_DIR}/." "$SRC_ROOT/"
  [ "$(git -C "$SRC_ROOT" rev-parse HEAD)" = "$1" ] \
    || die "checked-out commit $(git -C "$SRC_ROOT" rev-parse HEAD) differs from the expected commit $1"
}

# baseline_worktree COMMIT   check out the baseline commit at ${BASE_ROOT} (once)
baseline_worktree() {
  if [ ! -e "$BASE_ROOT/.git" ]; then
    git -C "$SRC_ROOT" worktree add --detach "$BASE_ROOT" "$1" >/dev/null
  fi
}

# fingerprint DIR   one hash over the content of every file, excluding git and caches.
# Plan writes it, Apply recomputes it on its own checkout.
fingerprint() {
  ( cd "$1" && find . -type f ! -path '*/.git/*' ! -path '*/.terragrunt-cache/*' ! -path '*/.terraform/*' ! -path './plan-output/*' -print0 \
    | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}' )
}

# execution_commit EXECUTION_ID   source commit of a pipeline execution
execution_commit() {
  aws codepipeline get-pipeline-execution --pipeline-name "$PIPELINE_NAME" --pipeline-execution-id "$1" \
    --query 'pipelineExecution.artifactRevisions' --output json \
    | jq -r --arg n "$SOURCE_ARTIFACT_NAME" '(map(select(.name == $n)) | first // .[0]).revisionId // empty'
}

# assume_target_role SESSION_NAME
# Switches this process to the target account role and proves it worked. A failed
# assume-role must stop here: otherwise the build silently keeps the CodeBuild role.
assume_target_role() {
  require TARGET_ROLE_ARN TARGET_ACCOUNT_ID
  local creds ak sk st account
  creds=$(aws sts assume-role --role-arn "$TARGET_ROLE_ARN" --role-session-name "$1" \
            --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text) \
    || die "could not assume ${TARGET_ROLE_ARN}"
  read -r ak sk st <<< "$creds"
  [ -n "$ak" ] && [ -n "$sk" ] && [ -n "$st" ] || die "assume-role returned no credentials for ${TARGET_ROLE_ARN}"
  export AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st"
  account=$(aws sts get-caller-identity --query Account --output text) || die "get-caller-identity failed with the target role"
  [ "$account" = "$TARGET_ACCOUNT_ID" ] || die "target role is in account ${account}, expected ${TARGET_ACCOUNT_ID}"
  echo "Using ${TARGET_ROLE_ARN} in account ${account}"
}

# filters_for "UNIT_PATHS"   one exact-path --filter per unit (newline separated input).
# No graph operators: Terragrunt runs exactly these units and adds nothing. Sets FILTERS.
filters_for() {
  local u
  FILTERS=()
  while IFS= read -r u; do
    [ -n "$u" ] && FILTERS+=(--filter "{./${u#"${ENV_PATH}"/}}")
  done <<< "$1"
}

# redact FILE   best-effort masking of secrets in human-readable plan text
redact() {
  sed -E -i \
    -e 's/\b(AKIA|ASIA)[0-9A-Z]{16}\b/[REDACTED-AWS-KEY-ID]/g' \
    -e 's/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/[REDACTED-JWT]/g' \
    -e 's/([Bb]earer )[A-Za-z0-9._~+\/-]{16,}/\1[REDACTED]/g' \
    -e 's/((password|secret|token|api_key|secret_key|private_key)[A-Za-z_]*[[:space:]]*[=:][[:space:]]*)"[^"]+"/\1"[REDACTED]"/gI' "$1"
}

# Extra flags for 'terragrunt run --all', for example --parallelism 4 (bash array)
read -ra EXTRA <<< "${TG_RUN_EXTRA_ARGS:-}"
