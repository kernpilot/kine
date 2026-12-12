#!/usr/bin/env bash
# upstream-sync_test.sh: tests for kubehz/sync-upstream.sh,
# kubehz/verify-sync.sh, kubehz/open-pr.sh and the run: blocks of
# .github/workflows/kubehz-upstream-sync.yml. The test reads each block from
# the workflow file and runs it as the runner does (bash -e), against a fake
# origin (a bare repository), a fake upstream and a local stub of the GitHub
# API. No network. Needs python3 with PyYAML, curl, jq and yq v4.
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
MARK='<!-- kubehz-upstream-sync -->'
TITLE="upstream-sync: the weekly sync needs a hand"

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
issue_posts() { jq -c 'select(.method == "POST" and (.path | startswith("/repos/o/r/issues")))' "$WORK/requests.jsonl"; }
issue_titles() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.title' "$WORK/requests.jsonl"; }
issue_body() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.body' "$WORK/requests.jsonl"; }
issue_labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl"; }
pr_posts() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/pulls") | .body' "$WORK/requests.jsonl"; }
# itext <job>: the issue text that the job wrote for the report job.
itext() { cat "$WORK/rt/issue/$1.md" 2>/dev/null || true; }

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
  cp "$HERE/sync-upstream.sh" "$HERE/run-unit-steps.sh" "$HERE/verify-sync.sh" "$HERE/open-issue.sh" "$HERE/open-pr.sh" kubehz/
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
MAIN0=$(git -C "$WORK/origin.git" rev-parse main)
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

# fresh <dir>: what actions/checkout leaves on a new runner (all branches and
# tags of origin, no upstream remote). checkout <dir>: the same, plus the
# upstream remote that the state job adds (here it points to the fake
# upstream).
fresh() {
  rm -rf "$1"
  git clone -q "$WORK/origin.git" "$1"
}
checkout() {
  fresh "$1"
  git -C "$1" remote add upstream "$WORK/up"
}

# step <name> <dir> [VAR=value...]: run one run: block of the workflow in <dir>.
# Sets rc, OUT (stdout + stderr) and OUTPUTS (the GITHUB_OUTPUT of the step).
# RUNNER_TEMP is $WORK/rt for every job, so a test can hand the bundle of
# the test job to the publish job.
step() {
  local name=$1 dir=$2
  shift 2
  python3 - "$WORKFLOW" "$name" >"$WORK/step.sh" <<'EOF'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
match = [s for j in jobs.values() for s in j["steps"] if s.get("name") == sys.argv[2]]
assert len(match) == 1, f"no single step named {sys.argv[2]!r}"
print(match[0]["run"])
EOF
  mkdir -p "$WORK/rt"
  : >"$WORK/output"
  rc=0
  OUT=$(cd "$dir" && env PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/output" \
    GITHUB_STEP_SUMMARY="$WORK/summary" GITHUB_API_URL="$API" GITHUB_REPOSITORY=o/r \
    RUN_URL=https://example.test/run PREFIX="" ISSUE_LABEL=ci-red:upstream-sync ISSUE_MARKER="$MARK" \
    STUCK_DAYS=14 UPSTREAM="$WORK/up" "$@" \
    bash --noprofile --norc -e "$WORK/step.sh" 2>&1) || rc=$?
  OUTPUTS=$(cat "$WORK/output")
}
output() { sed -n "s/^$1=//p" <<<"$OUTPUTS" | tail -n1; }
# reset_api: a new scenario, no requests, and no issue texts of other cases.
reset_api() { : >"$WORK/requests.jsonl"; scenario "${1:-}"; rm -rf "$WORK/rt/issue"; }
short() { tail -n "${2:-3}" <<<"$1" | tr '\n' ' '; }

# --- state: Read the sync state ---------------------------------------------
# Upstream has a tag named origin/main (on v1.0.1). The state job fetches all
# upstream tags; the full ref keeps the tag from shadowing the base.
git -C "$WORK/up" tag origin/main 'v1.0.1^{commit}'
reset_api
checkout "$WORK/c0"
step "Read the sync state" "$WORK/c0"
if [[ $rc -eq 0 && "$(output base)" == v1.0.0 && "$(output target)" == v1.0.4 && -z "$(output skip)" &&
  -z "$(output move_upstream_master)" && "$(output main_sha)" == "$MAIN0" ]]; then
  pass "state: base v1.0.0, target v1.0.4 (the rc tag and the fork tag do not count), upstream-master in place, main pinned"
else fail "state: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")] $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.1
if [[ $rc -eq 0 && "$(output target)" == v1.0.1 ]]; then pass "state: a dispatch tag is the target"; else fail "state input: rc=$rc $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.5-rc.1
if [[ $rc -ne 0 && "$OUT" == *"not a vX.Y.Z tag"* ]]; then pass "state: an rc tag is refused"; else fail "state rc tag: rc=$rc $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v9.9.9
if [[ $rc -ne 0 && "$OUT" == *"upstream has no tag v9.9.9"* ]]; then pass "state: an unknown tag is refused"; else fail "state unknown: rc=$rc $(short "$OUT")"; fi
if [[ "$(git -C "$WORK/c0" rev-parse -q --verify refs/tags/origin/main)" == "$(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')" ]]; then
  pass "state: the upstream tag origin/main was fetched and did not shadow the base (main pinned above)"
else fail "state: the tag origin/main was not fetched; the shadow case did not run"; fi
git -C "$WORK/up" tag -d origin/main >/dev/null

# --- state: Check for an open sync PR ---------------------------------------
ago() { date -u -d "$1 days ago" +%Y-%m-%dT%H:%M:%SZ; }
pr_json() { # <number> <head> <repo> <days ago>
  jq -cn --argjson n "$1" --arg h "$2" --arg repo "$3" --arg c "$(ago "$4")" \
    '{number: $n, head: {ref: $h, repo: {full_name: $repo}}, base: {ref: "main"}, created_at: $c, html_url: ("https://example.test/o/r/pull/" + ($n | tostring))}'
}
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 2)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(output open)" == true && -z "$(itext state)" && "$OUT" == *"#5"*"2 days"* ]]; then
  pass "open PR: a young sync PR stops a new sync, with no issue text"
else fail "open PR young: rc=$rc text=[$(itext state)] $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 20)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(itext state)" == *"The sync PR #5 (sync/v1.0.1) is open for 20 days"* && -z "$(issue_posts)" ]]; then
  pass "open PR: a sync PR open for 20 days is a stuck sync: an issue text, a failed step, no issue call in the job"
else fail "open PR stuck: rc=$rc text=[$(itext state)] posts=$(issue_posts) $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 6 sync/v1.0.1 someone/fork 30), $(pr_json 7 feature/x o/r 30)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && -z "$(output open)" && -z "$(itext state)" ]]; then
  pass "open PR: a sync/ branch of another repository and a branch that is not sync/ do not count"
else fail "open PR filter: rc=$rc open=$(output open) text=[$(itext state)]"; fi
reset_api '{"GET /repos/o/r/pulls": [500, {"message": "boom"}]}'
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$OUT" == *"HTTP 500"* && -z "$(itext state)" ]]; then
  pass "open PR: a failed list fails the step and leaves the text to the report job"
else fail "open PR 500: rc=$rc $(short "$OUT")"; fi
# The branch of the target exists without an open PR.
git -C "$WORK/seed" push -q "$WORK/origin.git" "main:refs/heads/sync/v1.0.4"
checkout "$WORK/c0b"
reset_api
step "Check for an open sync PR" "$WORK/c0b" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(itext state)" == *"sync/v1.0.4 exists"* ]]; then
  pass "open PR: the branch of the target without an open PR writes an issue text"
else fail "open PR leftover branch: rc=$rc text=[$(itext state)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.4

# --- test: a conflict ---------------------------------------------------------
reset_api
checkout "$WORK/c1"
step "Merge and test" "$WORK/c1" TAG=v1.0.2 MAIN_SHA="$MAIN0"
apply_rc=$(output rc)
if [[ "$apply_rc" == 2 && -z "$(git -C "$WORK/c1" diff --name-only HEAD)" && ! -e "$WORK/c1/.git/MERGE_HEAD" ]]; then
  pass "conflict: exit 2, the merge is stopped, the tree is clean"
else fail "conflict: rc=$apply_rc $(short "$OUT" 5)"; fi
step "Write the issue text for a sync that needs a hand" "$WORK/c1" TAG=v1.0.2 RC="$apply_rc"
if [[ $rc -eq 1 && "$(itext test)" == *"has a conflict (sync-upstream.sh exit 2)"* &&
  "$(itext test)" == *'`s.txt` (the patches on main in this file: P9)'* && "$OUT" == *"::error"* ]]; then
  pass "conflict: an issue text that names the file and the patch, and a failed step"
else fail "conflict text: rc=$rc text=[$(itext test | head -n 8 | tr '\n' ' ')]"; fi

# --- test: a failed unit.yml step ----------------------------------------------
reset_api
checkout "$WORK/c2"
step "Merge and test" "$WORK/c2" TAG=v1.0.3 MAIN_SHA="$MAIN0"
if [[ "$(output rc)" == 3 ]] && grep -q 'the unit.yml step failed: fake unit' "$WORK/rt/sync/report.md"; then
  pass "test failure: exit 3, the report names the failed unit.yml step"
else fail "test failure: rc=$(output rc) $(short "$OUT" 5)"; fi

# --- test: the checks -----------------------------------------------------------
reset_api
checkout "$WORK/c3"
step "Merge and test" "$WORK/c3" TAG=v1.0.4 MAIN_SHA="$MAIN0"
if [[ "$(output rc)" == 3 ]] && grep -q 'KUBEHZ-PATCH markers differ' "$WORK/rt/sync/report.md" &&
  grep -qF '`pkg/kubehz_new.go`' "$WORK/rt/sync/report.md"; then
  pass "checks: a new marker and a new kubehz_ file from upstream fail both checks (exit 3)"
else fail "checks: rc=$(output rc) report=$(tr '\n' ' ' <"$WORK/rt/sync/report.md") $(short "$OUT" 5)"; fi

# --- test: a clean sync, and the bundle -----------------------------------------
reset_api
checkout "$WORK/c4"
# A local tag named origin/main (on v1.0.1) must not shadow the base of the
# merge: with it, a short name would say that main has v1.0.1 already.
git -C "$WORK/c4" fetch -q "$WORK/up" 'refs/tags/v1.0.1:refs/tags/origin/main'
step "Merge and test" "$WORK/c4" TAG=v1.0.1 MAIN_SHA="$MAIN0"
main_sha="$MAIN0"
parents=$(git -C "$WORK/c4" log -1 --format=%P HEAD)
if [[ "$(output rc)" == 0 && "$(git -C "$WORK/c4" symbolic-ref --short HEAD)" == sync/v1.0.1 &&
  "$parents" == "$MAIN0 $(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')" ]]; then
  pass "clean: exit 0, sync/v1.0.1 is a merge commit of main and the tag"
else fail "clean: rc=$(output rc) parents=$parents $(short "$OUT" 5)"; fi
if grep -q 'The run: steps of the unit-tests job of unit.yml passed' "$WORK/rt/sync/report.md"; then
  pass "clean: the report says the unit.yml steps passed"
else fail "clean: report=$(tr '\n' ' ' <"$WORK/rt/sync/report.md")"; fi
step "Bundle the merge" "$WORK/c4" TAG=v1.0.1 MAIN_SHA="$main_sha"
head=$(output head)
cp "$WORK/rt/sync/sync.bundle" "$WORK/good.bundle"
# The prerequisites are the header lines "-<commit> ..." before the first empty line.
prereqs=$(sed -n '2,/^$/p' "$WORK/good.bundle" | grep -aoE '^-[0-9a-f]{40}' | cut -c2- | sort | tr '\n' ' ')
if [[ $rc -eq 0 && "$head" == "$(git -C "$WORK/c4" rev-parse HEAD)" &&
  "$(git bundle list-heads "$WORK/good.bundle" | awk '{print $2}')" == refs/heads/sync/v1.0.1 &&
  "$prereqs" == "$(printf '%s\n' "$MAIN0" "$(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')" | sort | tr '\n' ' ')" ]]; then
  pass "bundle: one ref, the merge commit, with main and the tag as prerequisites"
else fail "bundle: rc=$rc head=$head $(short "$OUT")"; fi

# --- publish: the check of the merge on a new runner -----------------------------
# verify <dir> <head> [main]: the bundle in $WORK/rt/sync, then the step.
verify() {
  reset_api
  step "Verify the merge" "$1" TAG="${TAG_V:-v1.0.1}" HEAD_SHA="$2" MAIN_SHA="${3:-$main_sha}"
}
fresh "$WORK/p4"
# The same tag on the runner of the publish job: the check reads the full ref.
git -C "$WORK/p4" fetch -q "$WORK/up" 'refs/tags/v1.0.1:refs/tags/origin/main'
verify "$WORK/p4" "$head"
if [[ $rc -eq 0 && "$(git -C "$WORK/p4" rev-parse refs/kubehz-sync/tested)" == "$head" && -z "$(itext publish)" &&
  "$OUT" == *"verify-sync: OK"* ]]; then
  pass "verify: the merge of the test job passes on a new runner without the upstream remote"
else fail "verify good: rc=$rc $(short "$OUT" 5)"; fi
if [[ "$(git -C "$WORK/p4" symbolic-ref --short HEAD)" == main && -z "$(git -C "$WORK/p4" status --porcelain)" && ! -e "$WORK/p4/u.txt" ]]; then
  pass "verify: the merged tree is not checked out"
else fail "verify: the checkout changed"; fi

step "Push the branch and open the PR" "$WORK/p4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=true
if [[ $rc -eq 0 ]] && ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null && [[ -z "$(pr_posts)" ]]; then
  pass "dry run: nothing pushed, no PR"
else fail "dry run: rc=$rc $(short "$OUT")"; fi
step "Push the branch and open the PR" "$WORK/p4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
pr=$(pr_posts)
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/sync/v1.0.1)" == "$head" &&
  "$(jq -r '.head + " " + .base' <<<"$pr")" == "sync/v1.0.1 main" && "$(output pr)" == 42 &&
  "$(jq -r .title <<<"$pr")" == "Sync with upstream v1.0.1 ($(git -C "$WORK/up" rev-parse --short=7 'v1.0.1^{commit}')) as a merge" ]]; then
  pass "clean: the checked commit is on origin and the PR into main is open"
else fail "clean push: rc=$rc pr=$pr $(short "$OUT")"; fi
if jq -r .body <<<"$pr" | grep -q 'never as a squash' && jq -r .body <<<"$pr" | grep -q 'GITHUB_TOKEN opened this pull request' &&
  jq -r .body <<<"$pr" | grep -q 'kubehz/verify-sync.sh' && [[ -z "$(issue_posts)" && -z "$(itext publish)" ]]; then
  pass "clean: the PR body has the merge rule, the check and the GITHUB_TOKEN note; no issue"
else fail "clean: PR body or an issue: posts=$(issue_posts)"; fi

# The same run again: the PR exists, open-pr.sh opens no second one.
reset_api '{"GET /repos/o/r/pulls": [200, [{"number": 42, "head": {"ref": "sync/v1.0.1"}, "base": {"ref": "main"}, "html_url": "https://example.test/o/r/pull/42"}]]}'
step "Push the branch and open the PR" "$WORK/p4" GH_TOKEN=t SYNC_TOKEN_SET=true TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
if [[ $rc -eq 0 && -z "$(pr_posts)" && "$(output pr)" == 42 ]]; then
  pass "open-pr: an open PR from the branch is reused"
else fail "open-pr reuse: rc=$rc posts=$(pr_posts) $(short "$OUT")"; fi

# GitHub refuses the PR.
reset_api '{"POST /repos/o/r/pulls": [403, {"message": "GitHub Actions is not permitted to create or approve pull requests."}]}'
step "Push the branch and open the PR" "$WORK/p4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
if [[ $rc -eq 1 && "$(itext publish)" == *"not permitted to create or approve pull requests"* && -z "$(issue_posts)" ]]; then
  pass "refused PR: an issue text with the API message, and a failed step"
else fail "refused PR: rc=$rc text=[$(itext publish)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.1

# GitHub refuses the push.
echo refs/heads/sync/v1.0.1 >"$WORK/reject-refs"
reset_api
step "Push the branch and open the PR" "$WORK/p4" GH_TOKEN=t SYNC_TOKEN_SET=false TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
if [[ $rc -eq 1 && "$(itext publish)" == *"workflows permission"* && -z "$(pr_posts)" ]] &&
  ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null; then
  pass "refused push: no branch, no PR, an issue text that names the token limit"
else fail "refused push: rc=$rc text=[$(itext publish)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"

# --- publish: merges that the check refuses --------------------------------------
# A clone of the test runner makes each bad commit; the bundle goes where the
# publish job reads it.
git clone -q "$WORK/c4" "$WORK/evil"
git -C "$WORK/evil" fetch -q "$WORK/up" 'refs/tags/*:refs/tags/*'
tag1=$(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')
# bad_bundle <ref> <commit> <excluded...>: the bundle of the publish job.
bad_bundle() {
  local ref=$1 c=$2
  shift 2
  git -C "$WORK/evil" update-ref "$ref" "$c"
  git -C "$WORK/evil" bundle create -q "$WORK/rt/sync/sync.bundle" "$ref" "$@" 2>/dev/null
}

# The test job reported another commit.
cp "$WORK/good.bundle" "$WORK/rt/sync/sync.bundle"
fresh "$WORK/p5"
verify "$WORK/p5" "$MAIN0"
if [[ $rc -eq 1 && "$OUT" == *"but the test job reported"* && "$(itext publish)" == *"did not accept the merge commit"* ]]; then
  pass "verify: a commit that is not the reported one fails, with an issue text"
else fail "verify reported: rc=$rc $(short "$OUT" 5)"; fi

# The merge commit has an extra file: the tree is not the merge of its parents.
git -C "$WORK/evil" checkout -q -B evil "$head"
printf 'echo hi\n' >"$WORK/evil/evil.sh"
git -C "$WORK/evil" add evil.sh
git -C "$WORK/evil" commit -q --amend --no-edit
evil=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.1 "$evil" "^$MAIN0" "^$tag1"
fresh "$WORK/p6"
verify "$WORK/p6" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"not the merge of its two parents"* && "$OUT" == *"evil.sh"* ]]; then
  pass "verify: a merge commit with an extra file fails, and the log names the file"
else fail "verify extra file: rc=$rc $(short "$OUT" 5)"; fi

# A commit with one parent and the tree of the merge.
one=$(git -C "$WORK/evil" commit-tree "${head}^{tree}" -p "$MAIN0" -m "not a merge")
bad_bundle refs/heads/sync/v1.0.1 "$one" "^$MAIN0"
fresh "$WORK/p7"
verify "$WORK/p7" "$one"
if [[ $rc -eq 1 && "$OUT" == *"has 1 parents"* ]]; then pass "verify: a commit that is not a merge fails"; else fail "verify one parent: rc=$rc $(short "$OUT" 5)"; fi

# The first parent is not a commit of main.
git -C "$WORK/evil" checkout -q -B side "$MAIN0"
printf 'side\n' >"$WORK/evil/side.txt"
git -C "$WORK/evil" add side.txt
git -C "$WORK/evil" commit -q -m side
side=$(git -C "$WORK/evil" rev-parse HEAD)
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.1
sidemerge=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.1 "$sidemerge" "^$MAIN0" "^$tag1"
fresh "$WORK/p8"
verify "$WORK/p8" "$sidemerge" "$side"
if [[ $rc -eq 1 && "$OUT" == *"is not a commit of refs/remotes/origin/main"* ]]; then
  pass "verify: a first parent that is not on main fails"
else fail "verify first parent: rc=$rc $(short "$OUT" 5)"; fi

# The second parent is not the tag (the bundle claims v1.0.1, the merge has v1.0.3).
git -C "$WORK/evil" checkout -q -B other "$MAIN0"
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.3
other=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.1 "$other" "^$MAIN0" "^$(git -C "$WORK/up" rev-parse 'v1.0.3^{commit}')"
fresh "$WORK/p9"
git -C "$WORK/p9" fetch -q "$WORK/up" 'refs/tags/v1.0.3:refs/tags/v1.0.3'
verify "$WORK/p9" "$other"
if [[ $rc -eq 1 && "$OUT" == *"but upstream v1.0.1 is"* ]]; then
  pass "verify: a merge of another tag fails"
else fail "verify second parent: rc=$rc $(short "$OUT" 5)"; fi

# A clean merge that changes the files of the fork (v1.0.4 adds a kubehz_ file).
git -C "$WORK/evil" checkout -q -B sync/v1.0.4 "$MAIN0"
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.4
fork=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.4 "$fork" "^$MAIN0" "^$(git -C "$WORK/up" rev-parse 'v1.0.4^{commit}')"
fresh "$WORK/p10"
TAG_V=v1.0.4 verify "$WORK/p10" "$fork"
if [[ $rc -eq 1 && "$OUT" == *"changes files of the fork: pkg/kubehz_new.go"* ]]; then
  pass "verify: a merge that changes the files of the fork fails"
else fail "verify fork files: rc=$rc $(short "$OUT" 5)"; fi

# A path from upstream with an LF and a workflow command in its name: the
# diagnostics escape it, so no line starts a command, in the log or the
# issue text.
git -C "$WORK/evil" checkout -q -B evil "$head"
printf 'x\n' >"$WORK/evil/"$'evil\n::warning::injected 100%'
git -C "$WORK/evil" add -A
git -C "$WORK/evil" commit -q --amend --no-edit
inj=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.1 "$inj" "^$MAIN0" "^$tag1"
fresh "$WORK/p12"
verify "$WORK/p12" "$inj"
if [[ $rc -eq 1 && "$(grep -c '^::warning' <<<"$OUT")" -eq 0 && "$OUT" == *"evil%0A::warning::injected 100%25"* &&
  "$(grep -c '^::' "$WORK/rt/issue/publish.md")" -eq 0 && "$(itext publish)" == *"evil%0A::warning::injected"* ]]; then
  pass "verify: a path with an LF and a command is escaped in the log and the issue text"
else fail "verify escape: rc=$rc $(grep -n '::' <<<"$OUT" | head -n 5 | tr '\n' ' ')"; fi

# The same in a failure message: upstream tag v1.0.6 adds such a path under
# kubehz/, so the clean merge fails the check of the files of the fork. (The
# tag goes away after the case: it is not a release for the other cases.)
git -C "$WORK/up" checkout -q -b r6 v1.0.0
mkdir -p "$WORK/up/kubehz"
printf 'x\n' >"$WORK/up/kubehz/"$'fork\n::warning::injected'
git -C "$WORK/up" add -A
git -C "$WORK/up" commit -q -m "upstream: a path in kubehz/"
git -C "$WORK/up" tag v1.0.6
git -C "$WORK/evil" fetch -q "$WORK/up" 'refs/tags/v1.0.6:refs/tags/v1.0.6'
git -C "$WORK/evil" checkout -q -B sync/v1.0.6 "$MAIN0"
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.6
inj6=$(git -C "$WORK/evil" rev-parse HEAD)
bad_bundle refs/heads/sync/v1.0.6 "$inj6" "^$MAIN0" "^$(git -C "$WORK/up" rev-parse 'v1.0.6^{commit}')"
fresh "$WORK/p14"
TAG_V=v1.0.6 verify "$WORK/p14" "$inj6"
if [[ $rc -eq 1 && "$(grep -c '^::warning' <<<"$OUT")" -eq 0 && "$OUT" == *"files of the fork: kubehz/fork%0A::warning::injected"* &&
  "$(grep -c '^::' "$WORK/rt/issue/publish.md")" -eq 0 ]]; then
  pass "verify: a path with an LF and a command in a failure message is escaped"
else fail "verify escape fail(): rc=$rc $(grep -n '::' <<<"$OUT" | head -n 5 | tr '\n' ' ')"; fi
git -C "$WORK/up" tag -d v1.0.6 >/dev/null

# A broken bundle.
printf 'not a bundle\n' >"$WORK/rt/sync/sync.bundle"
fresh "$WORK/p11"
verify "$WORK/p11" "$head"
if [[ $rc -eq 1 && "$OUT" == *"the bundle is not valid here"* ]]; then pass "verify: a broken bundle fails"; else fail "verify broken: rc=$rc $(short "$OUT" 5)"; fi

# --- upstream-master after a sync landed ------------------------------------------
# main merges v1.0.1 (the sync PR landed); upstream-master is still v1.0.0.
git -C "$WORK/c4" push -q "$WORK/origin.git" HEAD:refs/heads/main
reset_api
checkout "$WORK/c5"
step "Read the sync state" "$WORK/c5"
if [[ $rc -eq 0 && "$(output base)" == v1.0.1 && "$(output move_upstream_master)" == true ]]; then
  pass "state: after the sync landed, the base is v1.0.1 and upstream-master must move"
else fail "state after the sync: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")]"; fi
base_sha=$(output base_sha)
MAIN1=$(output main_sha)

# main moved (it has the sync of v1.0.1 now). A merge into the older main
# commit misses that change: the check refuses it, although the old commit
# is a commit of main, because the first parent must be the pinned base.
cp "$WORK/good.bundle" "$WORK/rt/sync/sync.bundle"
fresh "$WORK/p13"
verify "$WORK/p13" "$head" "$MAIN1"
if [[ $MAIN1 != "$MAIN0" && $rc -eq 1 && "$OUT" == *"the first parent is ${MAIN0}, but the base of this run is ${MAIN1}"* ]]; then
  pass "verify: a merge into an older commit of main fails (the first parent must be the pinned base)"
else fail "verify stale base: rc=$rc main1=$MAIN1 $(short "$OUT" 5)"; fi
# The test job merges into the pinned base, also when main moved after the
# state job read it.
checkout "$WORK/c6"
reset_api
step "Merge and test" "$WORK/c6" TAG=v1.0.3 MAIN_SHA="$MAIN0"
if [[ "$(output rc)" == 3 && "$(git -C "$WORK/c6" rev-parse 'HEAD^1')" == "$MAIN0" &&
  "$(git -C "$WORK/c6" rev-parse refs/remotes/origin/main)" == "$MAIN0" ]]; then
  pass "test: the merge goes into the pinned base, not into the newer main"
else fail "test pinned: rc=$(output rc) p1=$(git -C "$WORK/c6" rev-parse 'HEAD^1' 2>&1) $(short "$OUT" 5)"; fi

step "Read the sync state" "$WORK/c5" INPUT_TAG=v1.0.1
if [[ $rc -eq 0 && "$(output skip)" == true ]]; then pass "state: a tag that main has is skipped"; else fail "state skip: rc=$rc"; fi
fresh "$WORK/m5"
echo refs/heads/upstream-master >"$WORK/reject-refs"
step "Move upstream-master to the base" "$WORK/m5" GH_TOKEN=t BASE=v1.0.1 BASE_SHA="$base_sha"
if [[ $rc -eq 1 && "$(itext upstream-master)" == *"Move upstream-master to v1.0.1"* && -z "$(issue_posts)" &&
  "$(git -C "$WORK/origin.git" rev-parse refs/heads/upstream-master)" == "$(git -C "$WORK/up" rev-parse 'v1.0.0^{commit}')" ]]; then
  pass "upstream-master: a refused move writes an issue text and leaves the branch"
else fail "upstream-master refused: rc=$rc text=[$(itext upstream-master)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"
reset_api
step "Move upstream-master to the base" "$WORK/m5" GH_TOKEN=t BASE=v1.0.1 BASE_SHA="$base_sha"
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/upstream-master)" == "$base_sha" && -z "$(itext upstream-master)" ]]; then
  pass "upstream-master: moves to the base with a fast-forward"
else fail "upstream-master move: rc=$rc $(short "$OUT")"; fi

# --- report: the one issue of the workflow ------------------------------------------
fresh "$WORK/r1"
results() { printf 'state=%s upstream-master=%s test=%s publish=%s' "$@"; }
reset_api
mkdir -p "$WORK/rt/issue"
printf '### The sync of v1.0.2 needs a hand\n\nconflict text\n' >"$WORK/rt/issue/test.md"
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.2 RESULTS="$(results success skipped failure skipped)"
if [[ $rc -eq 0 && "$(issue_titles)" == "$TITLE" && "$(issue_labels)" == '["ci-red:upstream-sync"]' &&
  "$(issue_body | head -n1)" == "$MARK" ]] && issue_body | grep -q 'conflict text' && issue_body | grep -q 'Run: https://example.test/run'; then
  pass "report: one labelled issue with the constant title, the marker line, the text of the job and the run"
else fail "report: rc=$rc titles=[$(issue_titles)] $(short "$OUT")"; fi
reset_api
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.1 RESULTS="$(results success skipped success cancelled)"
if [[ $rc -eq 0 && "$(issue_titles)" == "$TITLE" ]] && issue_body | grep -q 'The job publish ended with the result: cancelled'; then
  pass "report: a cancelled job without a text gets a line"
else fail "report cancel: rc=$rc $(short "$OUT")"; fi
reset_api
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.1 RESULTS="$(results success success success success)"
if [[ $rc -eq 0 && ! -s "$WORK/requests.jsonl" ]]; then pass "report: no job needs a hand: no request"; else fail "report none: rc=$rc"; fi
reset_api "{\"GET /repos/o/r/issues\": [200, [$(jq -cn --arg m "$MARK" '{number: 7, user: {login: "github-actions[bot]"}, body: ($m + "\n\nold"), labels: [{name: "ci-red:upstream-sync"}]}')]],
  \"POST /repos/o/r/issues/7/comments\": [201, {\"html_url\": \"https://example.test/o/r/issues/7#c1\"}]}"
mkdir -p "$WORK/rt/issue"
printf '### The check of the merge of v1.0.1 failed\n' >"$WORK/rt/issue/publish.md"
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.1 RESULTS="$(results success skipped success failure)"
if [[ $rc -eq 0 && -z "$(issue_titles)" && "$(jq -r 'select(.method == "POST") | .path' "$WORK/requests.jsonl")" == /repos/o/r/issues/7/comments ]]; then
  pass "report: the open issue of the workflow gets a comment, no new issue"
else fail "report comment: rc=$rc $(short "$OUT")"; fi
reset_api
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.4 RESULTS="$(results failure skipped skipped skipped)" \
  PREFIX="[dry run] " ISSUE_LABEL="" ISSUE_MARKER='<!-- kubehz-upstream-sync:dry-run -->'
if [[ "$(issue_titles)" == "[dry run] $TITLE" && "$(issue_labels)" == null &&
  "$(issue_body | head -n1)" == '<!-- kubehz-upstream-sync:dry-run -->' ]]; then
  pass "dry run: the title starts with [dry run], another marker, and no label"
else fail "dry run issue: titles=[$(issue_titles)] labels=$(issue_labels)"; fi

# --- the structure ----------------------------------------------------------------
if python3 - "$WORKFLOW" <<'EOF'; then pass "structure: permissions, tokens, upstream code, credentials, the check before the token, pins"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
jobs = wf["jobs"]
errors = []
want = {
    "state": {"contents": "read", "pull-requests": "read"},
    "upstream-master": {"contents": "write"},
    "test": {"contents": "read"},
    "publish": {"contents": "write", "pull-requests": "write"},
    "report": {"contents": "read", "issues": "write"},
}
if wf.get("permissions") != {}:
    errors.append("the workflow gives permissions; each job states its own")
if set(jobs) != set(want):
    errors.append(f"jobs: {sorted(jobs)}")
for name, perms in want.items():
    if jobs.get(name, {}).get("permissions") != perms:
        errors.append(f"the permissions of {name}: {jobs.get(name, {}).get('permissions')}")
if "secrets." in yaml.safe_dump(wf.get("env", {})):
    errors.append("a secret in the env of the workflow")
# The test job runs upstream code: no secret, no token, no cache.
test = jobs["test"]
dump = yaml.safe_dump(test)
for word in ("secrets.", "github.token", "GH_TOKEN", "GITHUB_TOKEN"):
    if word in dump:
        errors.append(f"{word} in the test job")
if wf.get("cache-mode") != "none" or test.get("cache-mode") != "none":
    errors.append("the workflow or the test job has access to the Actions cache")
if "main_sha" in (test.get("outputs") or {}):
    errors.append("the test job reports the base; the state job pins it")
if test.get("env", {}).get("MAIN_SHA") != "${{ needs.state.outputs.main_sha }}":
    errors.append("the test job does not merge into the base of the state job")
setup = [s for s in test["steps"] if str(s.get("uses", "")).startswith("actions/setup-go@")]
if len(setup) != 1 or setup[0].get("with", {}).get("cache") is not False:
    errors.append("setup-go in the test job saves a cache")
if not [s for s in test["steps"] if s.get("name") == "Merge and test"][0].get("timeout-minutes"):
    errors.append("the merge step has no timeout-minutes")
# No other job runs upstream code, and the jobs with a write token never
# check out or merge the merged tree.
# (A printf, an echo or a comment line only names a command.)
for name, job in jobs.items():
    for s in job["steps"]:
        run = s.get("run", "")
        code = "\n".join(l for l in run.splitlines() if not re.match(r"\s*(printf|echo|#)", l))
        if name != "test" and (re.search(r"sync-upstream\.sh|run-unit-steps\.sh|\bgo (test|build|vet|run)\b", code)
                               or str(s.get("uses", "")).startswith("actions/setup-go@")):
            errors.append(f"upstream code can run in the job {name}")
        if name in ("publish", "upstream-master") and re.search(r"\bgit (checkout|switch|merge|reset|restore|worktree)\b", run):
            errors.append(f"the job {name} changes the checkout: {s.get('name')!r}")
# publish: after the test job, on its success only; the check comes before
# the first step with the token.
pub = jobs["publish"]
if "test" not in pub["needs"] or "needs.test.outputs.rc == '0'" not in pub["if"] or "always()" in pub["if"]:
    errors.append(f"publish runs without a passed test job: {pub['if']}")
names = [s.get("name") for s in pub["steps"]]
verify = names.index("Verify the merge")
if "kubehz/verify-sync.sh" not in pub["steps"][verify]["run"]:
    errors.append("the check step does not run kubehz/verify-sync.sh")
if pub.get("env", {}).get("MAIN_SHA") != "${{ needs.state.outputs.main_sha }}":
    errors.append("the check does not take the base from the state job")
for word in ("secrets.", "github.token", "GH_TOKEN", "GITHUB_TOKEN"):
    if word in yaml.safe_dump(pub.get("env") or {}):
        errors.append(f"{word} in the env of the publish job")
first_token = min(i for i, s in enumerate(pub["steps"]) if "GH_TOKEN" in (s.get("env") or {}))
if first_token < verify:
    errors.append("a step with the token comes before the check of the merge")
# GH_TOKEN only in these steps; the issue only with GITHUB_TOKEN.
write = "${{ secrets.UPSTREAM_SYNC_TOKEN || github.token }}"
allowed = {"Check for an open sync PR": "${{ github.token }}", "Move upstream-master to the base": write,
           "Push the branch and open the PR": write, "Open or update the issue": "${{ github.token }}"}
seen = set()
for name, job in jobs.items():
    for s in job["steps"]:
        tok = (s.get("env") or {}).get("GH_TOKEN")
        if tok is not None:
            seen.add(s.get("name"))
            if allowed.get(s.get("name")) != tok:
                errors.append(f"GH_TOKEN in {s.get('name')!r}: {tok}")
if seen != set(allowed):
    errors.append(f"GH_TOKEN steps: {sorted(seen)}")
# open-issue.sh only in the report job, with the constant title and the label.
for name, job in jobs.items():
    for s in job["steps"]:
        for line in s.get("run", "").splitlines():
            if "open-issue.sh" in line and (name != "report" or
                    '"${PREFIX}upstream-sync: the weekly sync needs a hand"' not in line or '"$ISSUE_LABEL"' not in line):
                errors.append(f"an issue call in {name}: {line.strip()}")
# Every job: GitHub-hosted, pins by SHA, no credentials kept, no expression
# in a run: block; each job but report keeps its issue text.
for name, job in jobs.items():
    if job.get("runs-on") != "ubuntu-latest":
        errors.append(f"{name}: a public fork runs on GitHub-hosted runners only")
    for s in job["steps"]:
        u = s.get("uses", "")
        if u and not re.search(r"@[0-9a-f]{40}$", u):
            errors.append(f"not pinned by SHA: {u}")
        if u.startswith("actions/checkout@") and s.get("with", {}).get("persist-credentials") is not False:
            errors.append(f"a checkout in {name} keeps credentials")
        if "${{" in s.get("run", ""):
            errors.append(f"an expression in the run: block of {s.get('name')!r}")
    if name != "report":
        keep = [s for s in job["steps"] if s.get("with", {}).get("name") == f"issue-{name}"]
        if len(keep) != 1 or keep[0].get("if") != "always()":
            errors.append(f"{name} does not keep its issue text on each result")
rep = jobs["report"]
if set(rep["needs"]) != set(jobs) - {"report"} or "always()" not in rep["if"] or "cancelled" not in rep["if"]:
    errors.append("the report job does not run after every job, on a failure and on a cancel")
env = wf["env"]
if "'<!-- kubehz-upstream-sync -->'" not in env["ISSUE_MARKER"] or "dry-run" not in env["ISSUE_MARKER"]:
    errors.append(f"ISSUE_MARKER: {env['ISSUE_MARKER']}")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
