#!/usr/bin/env bash
# RESOLVE: decides WHICH units this environment must deploy and writes manifest.json.
# Runs in the Plan action's pre_build phase with the CodeBuild role only (no target account).
#
# Baseline = source commit of the most recent OTHER execution of this pipeline whose
# deployment completed (see pipeline_history in common.sh), read from CodePipeline's
# execution history. Nothing is stored in SSM or DynamoDB.
#
# Required: ENV_PATH, PIPELINE_NAME, PIPELINE_EXECUTION_ID, SOURCE_COMMIT
# Optional: BOOTSTRAP, BASELINE_OVERRIDE, FULL_MODE, ACK_RENAMED_UNITS, ACK_PARTIAL_APPLY,
#           NATIVE_CROSSCHECK, IMPLICIT_DEPS_FILE, PLAN_ACTION_NAME, APPLY_ACTION_NAME,
#           SOURCE_ARTIFACT_NAME
# Writes:   ${PLAN_DIR}/manifest.json, manifest.sha256, env.txt
#           ${CI_STATE}/resolve.env  RESOLVE_MODE UNIT_COUNT ADDED_COUNT DESTROY_COUNT
#                                    BASELINE_COMMIT MANIFEST_SHA256

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
env_defaults
require PIPELINE_EXECUTION_ID
[ -n "${BASELINE_OVERRIDE:-}" ] || require PIPELINE_NAME
export PIPELINE_NAME="${PIPELINE_NAME:-}"
export IMPLICIT_DEPS_FILE="${IMPLICIT_DEPS_FILE:-ci/implicit-dependencies.json}"
export SOURCE_COMMIT="${SOURCE_COMMIT:-${CODEBUILD_RESOLVED_SOURCE_VERSION:-}}"
[[ "$SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "SOURCE_COMMIT is not a 40-hex commit: '${SOURCE_COMMIT}'"
[ -d "${CODEBUILD_SRC_DIR}/${ENV_PATH}" ] || die "${ENV_PATH} does not exist in the checkout"

export WORK_DIR="${CI_TMP}/resolve-work"
rm -rf "$WORK_DIR" "$PLAN_DIR" "${CI_STATE}/resolve.env"
mkdir -p "$WORK_DIR"

working_copy "$SOURCE_COMMIT"
mkdir -p "$PLAN_DIR"   # after the copy, so the working copy holds no plan output
[ "$(git -C "$SRC_ROOT" rev-parse --is-shallow-repository)" = "false" ] \
  || die "shallow clone. Configure the source action with output format 'Full clone'."
# A stray filters file would silently narrow Terragrunt discovery.
! find "$SRC_ROOT" -name '.terragrunt-filters' -not -path '*/.git/*' | grep -q . \
  || die ".terragrunt-filters exists in the repository (it would narrow discovery)"

# ---- 1. Baseline from CodePipeline history ---------------------------------------------------
# Action times are ISO strings or epoch numbers depending on CLI settings, so the selection
# is done in Python, not jq (see pipeline_history in common.sh).
BASE_COMMIT=""; BASE_SOURCE=""; SUSPECT_APPLY=""
if [ -n "${BASELINE_OVERRIDE:-}" ]; then
  BASE_COMMIT="$BASELINE_OVERRIDE"; BASE_SOURCE="override"
  echo "WARNING: BASELINE_OVERRIDE is set. Using ${BASE_COMMIT} instead of the pipeline history."
  [ -z "${PIPELINE_NAME:-}" ] || { pipeline_history "$WORK_DIR/history.env"; . "$WORK_DIR/history.env"; }
else
  pipeline_history "$WORK_DIR/history.env"
  . "$WORK_DIR/history.env"
  if [ -n "$LAST_OK_EXECUTION" ]; then
    [ "${BOOTSTRAP:-false}" != "true" ] \
      || die "BOOTSTRAP=true but execution ${LAST_OK_EXECUTION} already deployed ${ENV_PATH}"
    BASE_COMMIT=$(execution_commit "$LAST_OK_EXECUTION")
    BASE_SOURCE="pipeline-history:${LAST_OK_EXECUTION}"
  else
    if [ "${BOOTSTRAP:-false}" != "true" ]; then
      echo "ERROR: no completed deployment of ${ENV_PATH} found in the history of ${PIPELINE_NAME}." >&2
      die "Refusing to guess. Run once with BASELINE_OVERRIDE=<deployed commit>, or BOOTSTRAP=true (plans ALL units)."
    fi
    BASE_SOURCE="bootstrap"
  fi
fi
if [ -n "$BASE_COMMIT" ]; then
  [[ "$BASE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die "baseline is not a 40-hex commit: '${BASE_COMMIT}'"
fi

# Possible partial apply left by another execution.
if [ -n "${SUSPECT_APPLY:-}" ] && [ "${ACK_PARTIAL_APPLY:-false}" != "true" ]; then
  echo "ERROR: execution(s) ${SUSPECT_APPLY} abandoned or are still running an apply of ${ENV_PATH} after the last good baseline." >&2
  die "Infrastructure may be partly changed. Inspect it, then set ACK_PARTIAL_APPLY=true. (A plain 'Failed' apply does not block.)"
fi

# ---- 2. Mode ---------------------------------------------------------------------------------
if [ -z "$BASE_COMMIT" ]; then RESOLVE_MODE=bootstrap
elif [ "${FULL_MODE:-false}" = "true" ]; then RESOLVE_MODE=full
elif [ "$BASE_COMMIT" = "$SOURCE_COMMIT" ]; then RESOLVE_MODE=noop
else RESOLVE_MODE=incremental
fi
export RESOLVE_MODE BASE_COMMIT BASE_SOURCE
echo "Mode: ${RESOLVE_MODE}   baseline: ${BASE_COMMIT:-none}   source: ${SOURCE_COMMIT}"

# ---- 3. Commit validation and changed files --------------------------------------------------
if [ -n "$BASE_COMMIT" ]; then
  git -C "$SRC_ROOT" cat-file -e "${BASE_COMMIT}^{commit}" \
    || die "baseline commit ${BASE_COMMIT} is not in this clone (history rewritten or fetch failed)"
  git -C "$SRC_ROOT" merge-base --is-ancestor "$BASE_COMMIT" "$SOURCE_COMMIT" \
    || die "baseline ${BASE_COMMIT} is not an ancestor of ${SOURCE_COMMIT} (rollback or rewritten history)"
  # Written to a file first, so a Git failure stops the build instead of looking like 'no changes'.
  git -C "$SRC_ROOT" diff --name-status -z -M "$BASE_COMMIT" "$SOURCE_COMMIT" > "$WORK_DIR/changes.nul"
else
  : > "$WORK_DIR/changes.nul"
fi

# ---- 4. Inventories (Terragrunt is the source of truth for units, graph, reads) -------------
inventory() {
  ( cd "$1/${ENV_PATH}" && terragrunt find --json --dependencies --reading --no-filters-file ) > "$2"
  jq -e 'type == "array" and length > 0' "$2" >/dev/null || die "empty or invalid inventory $2"
}
if [ "$RESOLVE_MODE" != "noop" ]; then
  inventory "$SRC_ROOT" "$WORK_DIR/head.json"
  if [ -n "$BASE_COMMIT" ]; then
    baseline_worktree "$BASE_COMMIT"
    inventory "$BASE_ROOT" "$WORK_DIR/base.json"
  fi
fi

# ---- 5. Impact analysis -> manifest.json ----------------------------------------------------
python3 - <<'PY'
import json, os, sys, posixpath, fnmatch, subprocess, datetime, collections

E = os.environ['ENV_PATH'].strip('/')
SRC = os.environ['SRC_ROOT']
BASE_ROOT = os.environ['BASE_ROOT']
SOURCE = os.environ['SOURCE_COMMIT']
BASE = os.environ.get('BASE_COMMIT', '')
MODE = os.environ['RESOLVE_MODE']
WORK = os.environ['WORK_DIR']
OUT = os.environ['PLAN_DIR']

def die(msg):
    sys.stderr.write('ERROR: %s\n' % msg)
    sys.exit(1)

def _fwd(p):
    return p.replace('\\', '/').rstrip('/')

def norm(p, root):
    p = p.replace('\\', '/')
    for r in {_fwd(root), _fwd(os.path.realpath(root))}:
        if p.startswith(r + '/'):
            return posixpath.normpath(p[len(r) + 1:])
    if p.startswith('/') or (len(p) > 2 and p[1] == ':'):
        return p                      # absolute and outside the checkout: cannot match a repo file
    return posixpath.normpath(posixpath.join(E, p))

def load(path, root):
    with open(path) as fh:
        data = json.load(fh)
    units = {}
    for it in data:
        if it.get('type') != 'unit':
            continue
        units[norm(it['path'], root)] = {
            'deps': {norm(d, root) for d in (it.get('dependencies') or [])},
            'reading': {norm(r, root) for r in (it.get('reading') or [])},
        }
    return units

def topo(nodes, deps_of):
    nodes = set(nodes)
    indeg = {n: len([d for d in deps_of(n) if d in nodes]) for n in nodes}
    ready = sorted(n for n in nodes if indeg[n] == 0)
    order = []
    while ready:
        n = ready.pop(0)
        order.append(n)
        for m in sorted(nodes):
            if n in deps_of(m) and m not in order and m not in ready:
                indeg[m] -= 1
                if indeg[m] == 0:
                    ready.append(m)
        ready.sort()
    if len(order) != len(nodes):
        die('dependency cycle among: %s' % sorted(nodes - set(order)))
    return order

head, base = {}, {}
if MODE != 'noop':
    head = load(os.path.join(WORK, 'head.json'), SRC)
    if BASE:
        base = load(os.path.join(WORK, 'base.json'), BASE_ROOT)

    # Guards: inventory must be complete.
    on_disk = set()
    for d, dirs, files in os.walk(os.path.join(SRC, E)):
        dirs[:] = [x for x in dirs if not x.startswith('.')]
        if 'terragrunt.hcl' in files:
            on_disk.add(posixpath.relpath(d.replace('\\', '/'), SRC.replace('\\', '/')))
    if on_disk != set(head):
        die('unit discovery does not match terragrunt.hcl files on disk. only on disk: %s; only in inventory: %s'
            % (sorted(on_disk - set(head)), sorted(set(head) - on_disk)))
    for u, d in head.items():
        for must in (E + '/env.hcl', E + '/root.hcl'):
            if must not in d['reading']:
                die('unit %s does not read %s: the inventory looks incomplete' % (u, must))

dependents = collections.defaultdict(set)
for u, d in head.items():
    for dep in d['deps']:
        dependents[dep].add(u)

modules_of = {u: {posixpath.dirname(r) for r in d['reading'] if r.startswith('modules/')} for u, d in head.items()}

implicit = []
ipath = os.path.join(SRC, os.environ['IMPLICIT_DEPS_FILE'])
if os.path.exists(ipath):
    with open(ipath) as fh:
        implicit = json.load(fh)

# ---- changed files ------------------------------------------------------------------
toks = open(os.path.join(WORK, 'changes.nul'), 'rb').read().split(b'\0')
if toks and toks[-1] == b'':
    toks.pop()
changes, renames = [], []
i = 0
while i < len(toks):
    st = toks[i].decode()
    i += 1
    if st[0] in 'RC':
        old, new = toks[i].decode(), toks[i + 1].decode()
        i += 2
        changes.append(('D' if st[0] == 'R' else 'A', old))
        changes.append(('A', new))
        if st[0] == 'R':
            renames.append((old, new))
    else:
        changes.append((st[0], toks[i].decode()))
        i += 1

DOC_EXT = {'.md', '.txt', '.png', '.jpg', '.jpeg', '.gif', '.svg', '.pdf'}
def is_doc(f):
    return (posixpath.splitext(f)[1].lower() in DOC_EXT or posixpath.basename(f) == '.gitkeep'
            or f.startswith(('docs/', '.github/', 'tools/', 'ci/', 'infra/')))

def enclosing(f, units):
    c = [u for u in units if f.startswith(u + '/')]
    return max(c, key=len) if c else None

seeds = collections.defaultdict(list)
ignored, unmapped, not_consumed, other_env, covered = [], [], [], [], []

def add(u, reason):
    if reason not in seeds[u]:
        seeds[u].append(reason)

def process(st, f):
    hit = False
    direct = set()
    for u, d in head.items():
        if f == u + '/terragrunt.hcl' or f in d['reading']:
            add(u, '%s %s' % ({'A': 'added', 'D': 'deleted', 'M': 'changed'}.get(st, 'changed'), f)); hit = True
            direct.add(u)
    for u, d in base.items():
        if u in head and u not in direct and f in d['reading']:
            add(u, 'file it used to read was %s: %s' % ('deleted' if st == 'D' else 'changed', f)); hit = True
    if hit:
        return
    eb = enclosing(f, base)
    if eb and eb not in head:
        covered.append(f)            # belongs to a removed unit, handled below
        return
    if is_doc(f):
        ignored.append(f)
        return
    for u in head:
        for md in modules_of[u]:
            if f.startswith(md + '/'):
                add(u, 'file in its module %s: %s' % (md, f)); hit = True
    enc = enclosing(f, head)
    if enc:
        add(enc, 'file inside unit: %s' % f); hit = True
    for rule in implicit:
        if fnmatch.fnmatch(f, rule['pattern']):
            for u in rule['units']:
                if u in head:
                    add(u, 'implicit rule %s: %s' % (rule['pattern'], f)); hit = True
    if hit:
        return
    if f.startswith(E + '/'):
        unmapped.append(f)
    elif f.startswith('modules/'):
        not_consumed.append(f)
    else:
        other_env.append(f)

added = set(head) - set(base) if BASE else set()
removed = set(base) - set(head) if BASE else set()

if MODE in ('bootstrap', 'full'):
    for u in head:
        add(u, '%s mode: all units' % MODE)
for st, f in changes:
    process(st, f)
for u in sorted(added):
    add(u, 'added unit')

if unmapped:
    die('files under %s that no rule maps to a unit (fail closed): %s' % (E, sorted(unmapped)))

# ---- dependents ---------------------------------------------------------------------
selected = dict((u, list(r)) for u, r in seeds.items() if u in head)
queue = list(selected)
while queue:
    n = queue.pop()
    for m in dependents.get(n, ()):
        if m not in selected:
            selected[m] = ['downstream of %s' % n]
            queue.append(m)

# Added units cannot be planned together with a unit that needs their outputs
# (mock outputs are not allowed for plan in this repository).
for u in selected:
    bad = head[u]['deps'] & added
    if bad:
        die('%s depends on newly added unit(s) %s. A plan cannot read outputs that do not exist yet. Split into two merges.'
            % (u, sorted(bad)))

order = topo(selected, lambda n: head[n]['deps'])

# ---- removed units ------------------------------------------------------------------
ack = {x.strip() for x in os.environ.get('ACK_RENAMED_UNITS', '').split(',') if x.strip()}
destroy_units = []
for r in sorted(removed):
    renamed_to = None
    for old, new in renames:
        if old.startswith(r + '/'):
            tgt = enclosing(new, head)
            if tgt in added:
                renamed_to = tgt
    # Terragrunt silently drops a dependency whose directory no longer exists, so the
    # SOURCE graph cannot show who still points at the removed unit. Check the BASE graph:
    # a surviving dependent must have been edited in this diff AND must no longer mention
    # the removed unit's relative path in the HCL it reads.
    remaining = []
    for u in sorted(head):
        if u in base and r in base[u]['deps']:
            rel = posixpath.relpath(r, u)
            files = [u + '/terragrunt.hcl'] + [x for x in head[u]['reading'] if x.startswith(E + '/') and x.endswith('.hcl')]
            text = ''
            for x in files:
                try:
                    text += open(os.path.join(SRC, x), encoding='utf-8', errors='replace').read()
                except OSError:
                    pass
            if u not in seeds or rel in text or r in text:
                remaining.append(u)
    if remaining:
        die('removed unit %s is still referenced by %s. Remove the dependency first (or in the same change, and re-check).' % (r, remaining))
    if renamed_to and r not in ack:
        die('unit %s looks renamed to %s. State is keyed by path: migrate the state, then list %s in ACK_RENAMED_UNITS.' % (r, renamed_to, r))
    destroy_units.append({
        'path': r,
        'disposition': 'acknowledged-rename' if renamed_to else 'destroy-candidate',
        'renamed_to': renamed_to,
        'from_commit': BASE,
    })
cands = [d['path'] for d in destroy_units if d['disposition'] == 'destroy-candidate']
# Destroy dependents first: reverse of the creation order, computed on the BASELINE graph.
destroy_order = list(reversed(topo(cands, lambda n: base[n]['deps']))) if cands else []

# ---- native cross-check (lower bound) ---------------------------------------------
crosscheck = 'skipped'
if MODE == 'incremental' and os.environ.get('NATIVE_CROSSCHECK', 'enforce') != 'off':
    cmd = ['terragrunt', 'find', '--filter', '[%s...%s] | ./%s/**' % (BASE, SOURCE, E),
           '--filter-allow-destroy', '--json', '--no-filters-file']
    res = subprocess.run(cmd, cwd=SRC, capture_output=True, text=True)
    if res.returncode != 0:
        die('native cross-check failed (exit %d): %s' % (res.returncode, res.stderr[-800:]))
    native = set()
    for it in json.loads(res.stdout or '[]'):
        p = it['path'].replace('\\', '/')
        k = p.find(E + '/')
        native.add(p[k:] if k >= 0 else p)
    missing = native - set(selected) - removed
    if missing:
        die('native Terragrunt selected units the impact analysis did not: %s' % sorted(missing))
    crosscheck = 'pass'

# ---- manifest -----------------------------------------------------------------------
manifest = {
    'schema': 1,
    'environment': os.environ['ENV_NAME'],
    'env_path': E,
    'mode': MODE,
    'pipeline': {'execution_id': os.environ['PIPELINE_EXECUTION_ID'], 'name': os.environ['PIPELINE_NAME']},
    'source': {'commit': SOURCE},
    'baseline': {'commit': BASE or None, 'source': os.environ.get('BASE_SOURCE', ''),
                 'pipeline': os.environ['PIPELINE_NAME']},
    'tools': {'terraform': os.environ.get('TERRAFORM_VERSION'), 'terragrunt': os.environ.get('TERRAGRUNT_VERSION')},
    'detection': {'status': 'ok', 'native_crosscheck': crosscheck, 'unmapped_files': [],
                  'implicit_rules_file': bool(implicit)},
    'changed_files': [{'status': s, 'path': f} for s, f in changes],
    'ignored_files': sorted(ignored),
    'files_of_removed_units': sorted(covered),
    'modules_not_consumed_by_env': sorted(not_consumed),
    'other_environment_files': sorted(other_env),
    'units': [{'path': u, 'order': n + 1, 'reasons': selected[u]} for n, u in enumerate(order)],
    'added_units': sorted(added),
    'destroy_units': destroy_units,
    'destroy_order': destroy_order,
    'dependency_order': order,
    'created_at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
}
with open(os.path.join(OUT, 'manifest.json'), 'w') as fh:
    json.dump(manifest, fh, indent=2, sort_keys=True)
    fh.write('\n')
with open(os.path.join(WORK, 'resolve.env'), 'w') as fh:
    fh.write('UNIT_COUNT=%d\nADDED_COUNT=%d\nDESTROY_COUNT=%d\n' % (len(order), len(added), len(destroy_units)))
print('Units selected: %d, added: %d, removed: %d, ignored files: %d' % (len(order), len(added), len(removed), len(ignored)))
for u in order:
    print('  %s  <- %s' % (u, '; '.join(selected[u][:2])))
for d in destroy_units:
    print('  REMOVED %s (%s)' % (d['path'], d['disposition']))
PY

# ---- 6. Hash the manifest and hand the results to the next phase ----------------------------
. "$WORK_DIR/resolve.env"
( cd "$PLAN_DIR" && sha256sum manifest.json > manifest.sha256 )
printf '%s\n' "$ENV_PATH" > "$PLAN_DIR/env.txt"
MANIFEST_SHA256=$(cut -d' ' -f1 "$PLAN_DIR/manifest.sha256")
BASELINE_COMMIT="${BASE_COMMIT:-none}"
save resolve.env RESOLVE_MODE UNIT_COUNT ADDED_COUNT DESTROY_COUNT BASELINE_COMMIT MANIFEST_SHA256
echo "manifest sha256: ${MANIFEST_SHA256}"
