#!/usr/bin/env bash
# upstream-sync_test.sh: tests for kubehz/sync-upstream.sh, kubehz/open-pr.sh
# and the run: blocks of .github/workflows/kubehz-upstream-sync.yml. The test
# reads each block from the workflow file and runs it as the runner does
# (bash -e), against a fake origin (a bare repository), a fake upstream and a
# local stub of the GitHub API. No network. Needs python3 with PyYAML, curl,
# jq and yq v4.
#
#   kubehz/upstream-sync_test.sh
#
# Go is a stub that passes. The fake unit.yml has two steps: "go test" and a
# step that fails when the tree has the file fail-unit.
#
# The fake upstream tags, all on v1.0.0:
#   v1.0.1  adds u.txt: a clean merge
#   v1.0.2  changes line 2 of s.txt, which the fork patch changes: a conflict
#   v1.0.3  adds fail-unit: a clean merge, a failed unit.yml step
#   v1.0.4  adds pkg/kubehz_new.go with a marker line: a clean merge, both
#           checks fail
#   v1.0.5-rc.1 (not a release tag) and, on origin, v1.0.0-kubehz.1 (a fork tag)
#
# The backticks in single quotes are markdown code spans, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/kubehz-upstream-sync.yml}"
WORK=$(mktemp -d)
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=author GIT_AUTHOR_EMAIL=author@example.com
export GIT_COMMITTER_NAME=committer GIT_COMMITTER_EMAIL=committer@example.com
command -v yq >/dev/null || { echo "the test needs yq v4 on PATH"; exit 1; }
fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
commit() { git add -A && git commit -q -m "$1"; }

# The stub API: each request goes to requests.jsonl; scenario.json answers.
cat >"$WORK/stub.py" <<'EOF'
import json, sys, http.server
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def handle_one(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        path = self.path.split("?")[0]
        with open(f"{work}/requests.jsonl", "a") as f:
            f.write(json.dumps({"method": method, "path": path, "query": self.path.partition("?")[2],
                                "body": json.loads(body) if body else None}) + "\n")
        scenario = json.load(open(f"{work}/scenario.json"))
        status, payload = scenario.get(f"{method} {path}", [404, {"message": "Not Found"}])
        out = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def do_GET(self): self.handle_one("GET")
    def do_POST(self): self.handle_one("POST")
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(f"{work}/port", "w").write(str(s.server_address[1]))
s.serve_forever()
EOF
python3 "$WORK/stub.py" "$WORK" &
server_pid=$!
for _ in $(seq 50); do [[ -s "$WORK/port" ]] && break; sleep 0.1; done
[[ -s "$WORK/port" ]] || { echo "the stub server did not start"; exit 1; }
API="http://127.0.0.1:$(cat "$WORK/port")"
# scenario <extra json entries>: the base answers plus the extra ones.
scenario() {
  jq -n --argjson extra "${1:-{\}}" '{
    "GET /repos/o/r/labels/ci-red%3Aupstream-sync": [200, {"name": "ci-red:upstream-sync"}],
    "GET /repos/o/r/issues": [200, []],
    "POST /repos/o/r/issues": [201, {"number": 1, "html_url": "https://example.test/o/r/issues/1"}],
    "GET /repos/o/r/pulls": [200, []],
    "POST /repos/o/r/pulls": [201, {"number": 42, "html_url": "https://example.test/o/r/pull/42"}]
  } + $extra' >"$WORK/scenario.json"
}
issue_titles() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.title' "$WORK/requests.jsonl"; }
issue_body() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.body' "$WORK/requests.jsonl"; }
issue_labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl"; }
pr_posts() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/pulls") | .body' "$WORK/requests.jsonl"; }

# Go is a stub that passes.
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/go"
chmod +x "$WORK/bin/go"

# The fake upstream.
git init -q -b master "$WORK/up"
(
  cd "$WORK/up"
  printf 'line1\nline2\nline3\n' >s.txt && commit "upstream base" && git tag v1.0.0
  git checkout -q -b r1 v1.0.0 && printf 'u\n' >u.txt && commit "upstream: u.txt" && git tag v1.0.1
  git checkout -q -b r2 v1.0.0 && sed -i 's/^line2$/line2 upstream/' s.txt && commit "upstream: line2" && git tag v1.0.2
  git checkout -q -b r3 v1.0.0 && printf 'x\n' >fail-unit && commit "upstream: fail-unit" && git tag v1.0.3
  git checkout -q -b r4 v1.0.0 && mkdir -p pkg && printf '// KUBEHZ-PATCH P8 BEGIN\n// KUBEHZ-PATCH P8 END\n' >pkg/kubehz_new.go &&
    commit "upstream: a kubehz_ file" && git tag v1.0.4
  git checkout -q -b r5 v1.0.4 && printf 'rc\n' >rc.txt && commit "upstream: rc" && git tag v1.0.5-rc.1
)

# The fake origin: main = v1.0.0 + the fork patch (a marker block around line
# 2 of s.txt) + the scripts under test and a fake unit.yml. upstream-master is
# v1.0.0. The fork tag v1.0.0-kubehz.1 is on main.
git init -q --bare -b main "$WORK/origin.git"
git clone -q "$WORK/up" "$WORK/seed"
(
  cd "$WORK/seed"
  git checkout -q -b main v1.0.0
  printf 'line1\n// KUBEHZ-PATCH P9 BEGIN\nline2 kubehz\n// KUBEHZ-PATCH P9 END\nline3\n' >s.txt
  commit "kubehz: the fork patch"
  mkdir -p kubehz .github/workflows
  cp "$HERE/sync-upstream.sh" "$HERE/run-unit-steps.sh" "$HERE/open-issue.sh" "$HERE/open-pr.sh" kubehz/
  cat >.github/workflows/unit.yml <<'EOF'
name: Unit Tests
on: push
jobs:
  unit-tests:
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v6
    - name: go test
      run: go test ./...
      env:
        CGO_ENABLED: "1"
    - name: fake unit
      run: |
        test ! -e fail-unit
EOF
  commit "kubehz: the sync scripts"
  git tag v1.0.0-kubehz.1
  git push -q "$WORK/origin.git" main v1.0.0-kubehz.1
  git push -q "$WORK/origin.git" "$(git rev-parse 'v1.0.0^{commit}'):refs/heads/upstream-master"
)
# A pre-receive hook refuses each ref named in reject-refs, as GitHub refuses
# a push without the workflows permission.
: >"$WORK/reject-refs"
cat >"$WORK/origin.git/hooks/pre-receive" <<EOF
#!/bin/sh
while read -r old new ref; do
  if grep -qxF "\$ref" "$WORK/reject-refs"; then
    echo "refusing to allow a GitHub App to create or update workflow without workflows permission (\$ref)" >&2
    exit 1
  fi
done
exit 0
EOF
chmod +x "$WORK/origin.git/hooks/pre-receive"

# checkout <dir>: what actions/checkout leaves on the runner (all branches and
# tags, no upstream remote yet: the state step adds it; here it points to the
# fake upstream).
checkout() {
  rm -rf "$1"
  git clone -q "$WORK/origin.git" "$1"
  git -C "$1" remote add upstream "$WORK/up"
}

# step <name> <dir> [VAR=value...]: run one run: block of the workflow in <dir>.
# Sets rc, OUT (stdout + stderr) and OUTPUTS (the GITHUB_OUTPUT of the step).
step() {
  local name=$1 dir=$2
  shift 2
  python3 - "$WORKFLOW" "$name" >"$WORK/step.sh" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["sync"]["steps"]
match = [s for s in steps if s.get("name") == sys.argv[2]]
assert len(match) == 1, f"no single step named {sys.argv[2]!r}"
print(match[0]["run"])
EOF
  mkdir -p "$WORK/rt"
  : >"$WORK/output"
  rc=0
  OUT=$(cd "$dir" && env PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/output" \
    GITHUB_STEP_SUMMARY="$WORK/summary" GITHUB_API_URL="$API" GITHUB_REPOSITORY=o/r \
    RUN_URL=https://example.test/run PREFIX="" ISSUE_LABEL=ci-red:upstream-sync STUCK_DAYS=14 "$@" \
    bash --noprofile --norc -e "$WORK/step.sh" 2>&1) || rc=$?
  OUTPUTS=$(cat "$WORK/output")
}
output() { sed -n "s/^$1=//p" <<<"$OUTPUTS" | tail -n1; }
# The helpers and the reports stay in $WORK/rt across the cases, as in one job.
reset_api() { : >"$WORK/requests.jsonl"; scenario "${1:-}"; }
# prepare <dir>: checkout, then the helper step, as the job starts.
prepare() { checkout "$1"; step "Keep the helpers" "$1"; }
short() { tail -n "${2:-3}" <<<"$1" | tr '\n' ' '; }

# --- Read the sync state --------------------------------------------------
reset_api
prepare "$WORK/c0"
if grep -q 'open-issue.sh' <<<"$(python3 -c 'import sys,yaml; print([s for s in yaml.safe_load(open(sys.argv[1]))["jobs"]["sync"]["steps"] if s.get("name") == "Open the issue for a failed step"][0]["run"])' "$WORKFLOW")" &&
  [[ -x "$WORK/rt/open-issue.sh" && -x "$WORK/rt/open-pr.sh" ]]; then
  pass "helpers: the job keeps both helpers in RUNNER_TEMP"
else fail "helpers: not in RUNNER_TEMP"; fi
step "Read the sync state" "$WORK/c0"
if [[ $rc -eq 0 && "$(output base)" == v1.0.0 && "$(output target)" == v1.0.4 && -z "$(output skip)" &&
  -z "$(output move_upstream_master)" ]]; then
  pass "state: base v1.0.0, target v1.0.4 (the rc tag and the fork tag do not count), upstream-master in place"
else fail "state: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")] $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.1
if [[ $rc -eq 0 && "$(output target)" == v1.0.1 ]]; then pass "state: a dispatch tag is the target"; else fail "state input: rc=$rc $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.5-rc.1
if [[ $rc -ne 0 && "$OUT" == *"not a vX.Y.Z tag"* ]]; then pass "state: an rc tag is refused"; else fail "state rc tag: rc=$rc $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v9.9.9
if [[ $rc -ne 0 && "$OUT" == *"upstream has no tag v9.9.9"* ]]; then pass "state: an unknown tag is refused"; else fail "state unknown: rc=$rc $(short "$OUT")"; fi

# --- Check for an open sync PR --------------------------------------------
ago() { date -u -d "$1 days ago" +%Y-%m-%dT%H:%M:%SZ; }
pr_json() { # <number> <head> <repo> <days ago>
  jq -cn --argjson n "$1" --arg h "$2" --arg repo "$3" --arg c "$(ago "$4")" \
    '{number: $n, head: {ref: $h, repo: {full_name: $repo}}, base: {ref: "main"}, created_at: $c, html_url: ("https://example.test/o/r/pull/" + ($n | tostring))}'
}
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 2)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(output open)" == true && -z "$(issue_titles)" && "$OUT" == *"#5"*"2 days"* ]]; then
  pass "open PR: a young sync PR stops a new sync, with no issue"
else fail "open PR young: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 20)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync PR #5 waits for a merge" &&
  "$(issue_labels)" == '["ci-red:upstream-sync"]' && "$(output issued)" == true ]]; then
  pass "open PR: a sync PR open for 20 days is a stuck sync: a labelled issue and a failed step"
else fail "open PR stuck: rc=$rc issues=[$(issue_titles)] labels=$(issue_labels) $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 6 sync/v1.0.1 someone/fork 30), $(pr_json 7 feature/x o/r 30)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && -z "$(output open)" && -z "$(issue_titles)" ]]; then
  pass "open PR: a sync/ branch of another repository and a branch that is not sync/ do not count"
else fail "open PR filter: rc=$rc open=$(output open) issues=[$(issue_titles)]"; fi
reset_api '{"GET /repos/o/r/pulls": [500, {"message": "boom"}]}'
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$OUT" == *"HTTP 500"* && -z "$(output issued)" ]]; then
  pass "open PR: a failed list fails the step and leaves the issue to the last step"
else fail "open PR 500: rc=$rc $(short "$OUT")"; fi
# The branch of the target exists without an open PR.
git -C "$WORK/seed" push -q "$WORK/origin.git" "main:refs/heads/sync/v1.0.4"
prepare "$WORK/c0b"
reset_api
step "Check for an open sync PR" "$WORK/c0b" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.4 needs a hand" ]] && issue_body | grep -q 'sync/v1.0.4 exists'; then
  pass "open PR: the branch of the target without an open PR opens an issue"
else fail "open PR leftover branch: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.4

# --- Merge and test: a conflict -------------------------------------------
reset_api
prepare "$WORK/c1"
step "Merge and test" "$WORK/c1" TAG=v1.0.2
apply_rc=$(output rc)
report=$(output report)
if [[ "$apply_rc" == 2 && -x "$WORK/c1/kubehz/open-issue.sh" && -z "$(git -C "$WORK/c1" diff --name-only HEAD)" &&
  ! -e "$WORK/c1/.git/MERGE_HEAD" ]]; then
  pass "conflict: exit 2, the merge is stopped and the tree is clean"
else fail "conflict: rc=$apply_rc $(short "$OUT" 5)"; fi
step "Open the issue for a sync that needs a hand" "$WORK/c1" GH_TOKEN=t TAG=v1.0.2 REPORT="$report" RC="$apply_rc"
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.2 needs a hand" &&
  "$(issue_labels)" == '["ci-red:upstream-sync"]' && "$(output issued)" == true ]]; then
  pass "conflict: a labelled issue and a failed step"
else fail "conflict issue: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
if issue_body | grep -q 'has a conflict (sync-upstream.sh exit 2)' &&
  issue_body | grep -qF '`s.txt` (the patches on main in this file: P9)'; then
  pass "conflict: the issue names the file and the patch in it"
else fail "conflict: the body lacks the reason or the file: $(issue_body | head -n 8 | tr '\n' ' ')"; fi
if grep -q '::error' <<<"$OUT"; then pass "conflict: an ::error:: line"; else fail "conflict: no ::error:: line"; fi

# --- Merge and test: a failed unit.yml step --------------------------------
reset_api
prepare "$WORK/c2"
step "Merge and test" "$WORK/c2" TAG=v1.0.3
if [[ "$(output rc)" == 3 ]] && grep -q 'the unit.yml step failed: fake unit' "$(output report)"; then
  pass "test failure: exit 3, the report names the failed unit.yml step"
else fail "test failure: rc=$(output rc) $(short "$OUT" 5)"; fi

# --- Merge and test: the checks --------------------------------------------
reset_api
prepare "$WORK/c3"
step "Merge and test" "$WORK/c3" TAG=v1.0.4
report=$(output report)
if [[ "$(output rc)" == 3 ]] && grep -q 'KUBEHZ-PATCH markers differ' "$report" &&
  grep -qF '`pkg/kubehz_new.go`' "$report"; then
  pass "checks: a new marker and a new kubehz_ file from upstream fail both checks (exit 3)"
else fail "checks: rc=$(output rc) report=$(tr '\n' ' ' <"$report") $(short "$OUT" 5)"; fi

# --- Merge and test, push, PR: a clean sync ---------------------------------
reset_api
prepare "$WORK/c4"
step "Merge and test" "$WORK/c4" TAG=v1.0.1
report=$(output report)
parents=$(git -C "$WORK/c4" log -1 --format=%P HEAD)
if [[ "$(output rc)" == 0 && "$(git -C "$WORK/c4" symbolic-ref --short HEAD)" == sync/v1.0.1 &&
  "$parents" == "$(git -C "$WORK/c4" rev-parse origin/main) $(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')" ]]; then
  pass "clean: exit 0, sync/v1.0.1 is a merge commit of main and the tag"
else fail "clean: rc=$(output rc) parents=$parents $(short "$OUT" 5)"; fi
if grep -q 'The run: steps of the unit-tests job of unit.yml passed' "$report"; then
  pass "clean: the report says the unit.yml steps passed"
else fail "clean: report=$(tr '\n' ' ' <"$report")"; fi
step "Push the branch and open the PR" "$WORK/c4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=true
if [[ $rc -eq 0 ]] && ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null && [[ -z "$(pr_posts)" ]]; then
  pass "dry run: nothing pushed, no PR"
else fail "dry run: rc=$rc $(short "$OUT")"; fi
step "Push the branch and open the PR" "$WORK/c4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
pr=$(pr_posts)
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/sync/v1.0.1)" == "$(git -C "$WORK/c4" rev-parse HEAD)" &&
  "$(jq -r '.head + " " + .base' <<<"$pr")" == "sync/v1.0.1 main" && "$(output pr)" == 42 &&
  "$(jq -r .title <<<"$pr")" == "Sync with upstream v1.0.1 ($(git -C "$WORK/up" rev-parse --short=7 'v1.0.1^{commit}')) as a merge" ]]; then
  pass "clean: the branch is on origin and the PR into main is open"
else fail "clean push: rc=$rc pr=$pr $(short "$OUT")"; fi
if jq -r .body <<<"$pr" | grep -q 'never as a squash' && jq -r .body <<<"$pr" | grep -q 'GITHUB_TOKEN opened this pull request' &&
  [[ -z "$(issue_titles)" ]]; then
  pass "clean: the PR body has the merge rule and the GITHUB_TOKEN note; no issue"
else fail "clean: PR body or an issue: issues=[$(issue_titles)]"; fi

# The same run again: the PR exists, open-pr.sh opens no second one.
reset_api '{"GET /repos/o/r/pulls": [200, [{"number": 42, "head": {"ref": "sync/v1.0.1"}, "base": {"ref": "main"}, "html_url": "https://example.test/o/r/pull/42"}]]}'
step "Push the branch and open the PR" "$WORK/c4" GH_TOKEN=t SYNC_TOKEN_SET=true TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
if [[ $rc -eq 0 && -z "$(pr_posts)" && "$(output pr)" == 42 ]]; then
  pass "open-pr: an open PR from the branch is reused"
else fail "open-pr reuse: rc=$rc posts=$(pr_posts) $(short "$OUT")"; fi

# GitHub refuses the PR.
reset_api '{"POST /repos/o/r/pulls": [403, {"message": "GitHub Actions is not permitted to create or approve pull requests."}]}'
step "Push the branch and open the PR" "$WORK/c4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.1 needs a hand" && "$(output issued)" == true ]] &&
  issue_body | grep -q 'not permitted to create or approve pull requests'; then
  pass "refused PR: a labelled issue with the API message, and a failed step"
else fail "refused PR: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.1

# GitHub refuses the push.
echo refs/heads/sync/v1.0.1 >"$WORK/reject-refs"
reset_api
step "Push the branch and open the PR" "$WORK/c4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.1 needs a hand" && -z "$(pr_posts)" ]] &&
  ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null && issue_body | grep -q 'workflows permission'; then
  pass "refused push: no branch, no PR, a labelled issue that names the token limit"
else fail "refused push: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"

# --- upstream-master after a sync landed ------------------------------------
# main merges v1.0.1 (the sync PR landed); upstream-master is still v1.0.0.
git -C "$WORK/c4" push -q "$WORK/origin.git" HEAD:refs/heads/main
reset_api
prepare "$WORK/c5"
step "Read the sync state" "$WORK/c5"
if [[ $rc -eq 0 && "$(output base)" == v1.0.1 && "$(output move_upstream_master)" == true ]]; then
  pass "state: after the sync landed, the base is v1.0.1 and upstream-master must move"
else fail "state after the sync: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")]"; fi
base_sha=$(output base_sha)
step "Read the sync state" "$WORK/c5" INPUT_TAG=v1.0.1
if [[ $rc -eq 0 && "$(output skip)" == true ]]; then pass "state: a tag that main has is skipped"; else fail "state skip: rc=$rc"; fi
echo refs/heads/upstream-master >"$WORK/reject-refs"
step "Move upstream-master to the base" "$WORK/c5" GH_TOKEN=t BASE=v1.0.1 BASE_SHA="$base_sha"
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: move upstream-master to v1.0.1" && "$(output issued)" == true &&
  "$(git -C "$WORK/origin.git" rev-parse refs/heads/upstream-master)" == "$(git -C "$WORK/up" rev-parse 'v1.0.0^{commit}')" ]]; then
  pass "upstream-master: a refused move opens a labelled issue and leaves the branch"
else fail "upstream-master refused: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"
reset_api
step "Move upstream-master to the base" "$WORK/c5" GH_TOKEN=t BASE=v1.0.1 BASE_SHA="$base_sha"
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/upstream-master)" == "$base_sha" && -z "$(issue_titles)" ]]; then
  pass "upstream-master: moves to the base with a fast-forward"
else fail "upstream-master move: rc=$rc $(short "$OUT")"; fi

# --- the last step, and the structure ---------------------------------------
reset_api
step "Open the issue for a failed step" "$WORK/c5" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(issue_titles)" == "upstream-sync: the job failed" && "$(issue_labels)" == '["ci-red:upstream-sync"]' ]]; then
  pass "failed step: a labelled issue"
else fail "failed step: rc=$rc issues=[$(issue_titles)]"; fi
reset_api
step "Open the issue for a failed step" "$WORK/c5" GH_TOKEN=t TAG=v1.0.4 PREFIX="[dry run] " ISSUE_LABEL=""
if [[ "$(issue_titles)" == "[dry run] upstream-sync: the job failed" && "$(issue_labels)" == null ]]; then
  pass "dry run: the title starts with [dry run], and the issue has no label"
else fail "dry run issue: issues=[$(issue_titles)] labels=$(issue_labels)"; fi

if python3 - "$WORKFLOW" <<'EOF'; then pass "structure: tokens, credentials, labels, timeouts, the last step"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"]["sync"]
errors = []
if "GH_TOKEN" in job.get("env", {}):
    errors.append("GH_TOKEN is in the job env")
steps = {s.get("name") or s.get("uses"): s for s in job["steps"]}
need = {"Move upstream-master to the base", "Check for an open sync PR", "Push the branch and open the PR",
        "Open the issue for a sync that needs a hand", "Open the issue for a failed step"}
for name, s in steps.items():
    has = "GH_TOKEN" in (s.get("env") or {})
    if has != (name in need):
        errors.append(f"GH_TOKEN in {name!r}: {has}")
    run = s.get("run", "")
    if "github.event.inputs" in run or "${{" in run:
        errors.append(f"an expression in the run: block of {name!r}")
    for line in run.splitlines():
        if line.strip().startswith('"$RUNNER_TEMP/open-issue.sh"') and '"$ISSUE_LABEL"' not in line:
            errors.append(f"an issue without the label in {name!r}: {line.strip()}")
co = [s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@")][0]
if co["with"].get("persist-credentials") is not False:
    errors.append("the checkout keeps credentials")
if not steps["Merge and test"].get("timeout-minutes"):
    errors.append("the merge step has no timeout-minutes")
last = steps["Open the issue for a failed step"]["if"]
if "cancelled()" not in last:
    errors.append("the last step does not run on a cancel")
for name, s in steps.items():
    if "issued=true" in s.get("run", "") and f"steps.{s['id']}.outputs.issued" not in last:
        errors.append(f"the last step does not skip after {name!r} opened an issue")
for s in job["steps"]:
    if "uses" in s and not re.search(r"@[0-9a-f]{40}$", s["uses"]):
        errors.append(f"not pinned by SHA: {s['uses']}")
if job.get("runs-on") != "ubuntu-latest":
    errors.append("a public fork runs on GitHub-hosted runners only")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
