#!/usr/bin/env bash
# open-issue_test.sh: tests for open-issue.sh against a local stub of the
# GitHub REST API (python3, no network).
#
#   kubehz/open-issue_test.sh
#
# The stub records each request (method, path with the query, Authorization
# header, JSON body). The tests read the records back: a request that never
# arrived, or arrived with the wrong body, fails.
# The backticks in single quotes are markdown code spans, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/open-issue.sh"
WORK=$(mktemp -d)
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }

cat >"$WORK/stub.py" <<'EOF'
import json, sys, http.server
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def handle_one(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        with open(f"{work}/requests.jsonl", "a") as f:
            f.write(json.dumps({"method": method, "path": self.path,
                                "auth": self.headers.get("Authorization"),
                                "body": json.loads(body) if body else None}) + "\n")
        scenario = json.load(open(f"{work}/scenario.json"))
        path, _, query = self.path.partition("?")
        page = dict(p.split("=", 1) for p in query.split("&") if "=" in p).get("page")
        # A key with "#page=<n>" answers that page only; a key without it answers every page.
        key = f"{method} {path}"
        status, payload = scenario.get(f"{key}#page={page}", scenario.get(key, [404, {"message": "Not Found"}]))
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
printf 'line one\n`code` and "quotes"\n' >"$WORK/body.md"
MARK='<!-- kubehz-upstream-sync -->'
BOT='github-actions[bot]'

# run_case <scenario json> [api]: runs the script against the stub; sets rc,
# OUT, ERR. LABEL, when set, is the third argument of the script.
run_case() {
  printf '%s' "$1" >"$WORK/scenario.json"
  : >"$WORK/requests.jsonl"
  rc=0
  GH_TOKEN=test-token GITHUB_REPOSITORY=o/r GITHUB_API_URL="${2:-$API}" ISSUE_MARKER="$MARK" \
    "$SCRIPT" "upstream-sync: needs a hand" "$WORK/body.md" ${LABEL:+"$LABEL"} >"$WORK/out" 2>"$WORK/err" || rc=$?
  OUT=$(cat "$WORK/out")
  ERR=$(cat "$WORK/err")
}
req() { jq -r "$1" "$WORK/requests.jsonl"; }
new_issue() { req 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body | tojson'; }
comments() { req 'select(.method == "POST" and (.path | endswith("/comments"))) | .path'; }
# issue <number> <author> <body> [<label>] [pr]: one entry of the issue list.
issue() {
  jq -cn --argjson n "$1" --arg u "$2" --arg b "$3" --arg l "${4:-}" --arg pr "${5:-}" \
    '{number: $n, title: "upstream-sync: needs a hand", user: {login: $u}, body: $b,
      labels: (if $l == "" then [] else [{name: $l}] end)} + (if $pr == "" then {} else {pull_request: {}} end)'
}
NEW='"POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]'
COMMENT7='"POST /repos/o/r/issues/7/comments": [201, {"html_url": "https://example.test/o/r/issues/7#c1"}]'

# No issue of the workflow: a new issue with the title, and the body after the marker line.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 3 "$BOT" "other")"', '"$(issue 4 "$BOT" "$MARK" "" pr)"']], '"$NEW"'}'
if [[ $rc -eq 0 && "$OUT" == "opened https://example.test/o/r/issues/9" ]]; then pass "opens an issue and prints its URL"; else fail "open: rc=$rc out=$OUT err=$ERR"; fi
if [[ "$(req 'select(.method == "POST") | .body.title')" == "upstream-sync: needs a hand" &&
  "$(req 'select(.method == "POST") | .body.body')" == "$(printf '%s\n\n' "$MARK"; cat "$WORK/body.md")" ]]; then
  pass "the issue has the exact title, and its body is the marker line, an empty line and the body"
else fail "the issue arrived with another title or body: $(new_issue)"; fi
if [[ "$(req '.auth' | sort -u)" == "Bearer test-token" ]]; then pass "every request carries the token"; else fail "a request without the token"; fi
if [[ -z "$(req 'select(.path | contains("/labels")) | .path')" && "$(req 'select(.method == "POST") | .body | has("labels")')" == false &&
  "$(req 'select(.method == "GET") | .path')" != *"labels="* ]]; then
  pass "without a label: no label request, no labels in the issue, no label filter in the list"
else fail "a label request or labels without a label argument"; fi

# The issue of the workflow: a comment with the body, no new issue.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" "$MARK"$'\n\nold text')"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && "$OUT" == "commented on the open issue #7: https://example.test/o/r/issues/7#c1" &&
  "$(req 'select(.method == "POST") | .path')" == "/repos/o/r/issues/7/comments" &&
  "$(req 'select(.method == "POST") | .body.body')" == "$(cat "$WORK/body.md")" ]]; then
  pass "a comment with the body on the issue of the workflow, no new issue"
else fail "comment: rc=$rc out=$OUT err=$ERR"; fi

# The identity. A person opened an issue with the same title and copied the
# marker: the script does not use it.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 someone "$MARK"$'\n\ntext')"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && -z "$(comments)" && -n "$(new_issue)" ]]; then
  pass "identity: an issue of a person, with the title and the marker, is not used"
else fail "identity person: rc=$rc comments=[$(comments)] out=$OUT"; fi
# An issue of the bot with the same title, but without the marker (another workflow).
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" "no marker")"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && -z "$(comments)" && -n "$(new_issue)" ]]; then
  pass "identity: an issue of the bot without the marker is not used"
else fail "identity no marker: rc=$rc comments=[$(comments)] out=$OUT"; fi
# The marker must be the first line: a quote of it further down does not count.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" $'see\n'"$MARK")"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && -z "$(comments)" && -n "$(new_issue)" ]]; then
  pass "identity: the marker on the second line does not count"
else fail "identity line 2: rc=$rc comments=[$(comments)] out=$OUT"; fi
# Another marker (a dry run) is another issue.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" '<!-- kubehz-upstream-sync:dry-run -->')"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && -z "$(comments)" && -n "$(new_issue)" ]]; then
  pass "identity: an issue with another marker is not used"
else fail "identity other marker: rc=$rc comments=[$(comments)] out=$OUT"; fi
# A body that a person edited in the web UI has CRLF line ends: still the issue.
run_case '{"GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" "$MARK"$'\r\n\r\nedited')"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && "$(comments)" == "/repos/o/r/issues/7/comments" && -z "$(new_issue)" ]]; then
  pass "identity: the marker line with CRLF counts"
else fail "identity CRLF: rc=$rc out=$OUT err=$ERR"; fi

# The issue of the workflow is on page 2: the search follows the pages.
full_page=$(jq -cn --arg u "$BOT" '[range(100) | {number: (1000 + .), title: "other", user: {login: $u}, body: "x"}]')
run_case '{"GET /repos/o/r/issues#page=1": [200, '"${full_page}"'],
           "GET /repos/o/r/issues#page=2": [200, ['"$(issue 7 "$BOT" "$MARK")"']], '"$COMMENT7"'}'
if [[ $rc -eq 0 && "$OUT" == *"#7"* && "$(req 'select(.method == "GET") | .path' | grep -c 'page=2')" -eq 1 ]]; then
  pass "finds the issue on page 2 and comments on it"
else fail "page 2: rc=$rc out=$OUT err=$ERR"; fi

# The token cannot write issues: exit 1 and a loud error with the API message.
run_case '{"GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [403, {"message": "Resource not accessible by integration"}]}'
if [[ $rc -eq 1 && "$ERR" == *"::error"*"HTTP 403"*"Resource not accessible by integration"* ]]; then
  pass "a refused issue exits 1 with the status and the API message"
else fail "403: rc=$rc err=$ERR"; fi

# The annotation escapes the API message: a CR, an LF or a % in it cannot
# start another workflow command.
run_case '{"GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [403, {"message": "no\r\n::warning::injected 100%"}]}'
if [[ $rc -eq 1 && "$(wc -l <"$WORK/err")" -eq 1 && "$(grep -c '^::' "$WORK/err")" -eq 1 &&
  "$ERR" == "::error title=open-issue::cannot open an issue: HTTP 403, want 201. no%0D%0A::warning::injected 100%25" ]]; then
  pass "the annotation is one line: %, CR and LF are escaped"
else fail "escape: rc=$rc err=$(cat -A "$WORK/err")"; fi

# The token cannot read issues: exit 1 before any write.
run_case '{"GET /repos/o/r/issues": [401, {"message": "Bad credentials"}]}'
if [[ $rc -eq 1 && "$ERR" == *"HTTP 401"* && -z "$(req 'select(.method == "POST") | .path')" ]]; then
  pass "a refused list exits 1 and writes nothing"
else fail "401: rc=$rc err=$ERR"; fi

# No API at all: exit 1 with status 000.
run_case '{}' "http://127.0.0.1:1"
if [[ $rc -eq 1 && "$ERR" == *"HTTP 000"* ]]; then pass "an unreachable API exits 1"; else fail "unreachable: rc=$rc err=$ERR"; fi

# The label cases. The label path is URL-encoded (the colon is %3A).
LABEL="ci-red:upstream-sync"
LPATH="/repos/o/r/labels/ci-red%3Aupstream-sync"

# The label exists: the list asks for the label, the new issue carries it,
# and no label is made.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, []], '"$NEW"'}'
if [[ $rc -eq 0 && "$(req 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels | tojson')" == '["ci-red:upstream-sync"]' &&
  -z "$(req 'select(.method == "POST" and .path == "/repos/o/r/labels") | .path')" &&
  "$(req 'select(.method == "GET" and (.path | startswith("/repos/o/r/issues?"))) | .path')" == *"labels=ci-red%3Aupstream-sync"* &&
  "$(head -n1 "$WORK/requests.jsonl" | jq -r '.method + " " + .path')" == "GET $LPATH" ]]; then
  pass "an existing label: read first, the list filters by it, the new issue carries it"
else fail "existing label: rc=$rc out=$OUT err=$ERR"; fi

# The label is missing: the script makes it, then opens the issue with it.
run_case '{"POST /repos/o/r/labels": [201, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, []], '"$NEW"'}'
order=$(req 'select(.method == "POST") | .path' | tr '\n' ' ')
if [[ $rc -eq 0 && "$(req 'select(.path == "/repos/o/r/labels") | .body.name')" == "$LABEL" &&
  -n "$(req 'select(.path == "/repos/o/r/labels") | .body.color')" &&
  "$order" == "/repos/o/r/labels /repos/o/r/issues " &&
  "$(req 'select(.path == "/repos/o/r/issues" and .method == "POST") | .body.labels | tojson')" == '["ci-red:upstream-sync"]' ]]; then
  pass "a missing label: made first, then the new issue carries it"
else fail "missing label: rc=$rc order=$order out=$OUT err=$ERR"; fi

# Another run made the label after the read: the create answers 422, and the
# script goes on.
run_case '{"POST /repos/o/r/labels": [422, {"message": "Validation Failed"}],
           "GET /repos/o/r/issues": [200, []], '"$NEW"'}'
if [[ $rc -eq 0 && "$OUT" == "opened https://example.test/o/r/issues/9" ]]; then
  pass "a 422 on the label create (made by another run) is a pass"
else fail "label 422: rc=$rc out=$OUT err=$ERR"; fi

# The issue of the workflow has the label: a comment, and no label request.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" "$MARK" "$LABEL")"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && "$OUT" == "commented on the open issue #7: https://example.test/o/r/issues/7#c1" &&
  -z "$(req 'select(.method == "POST" and (.path | contains("/labels"))) | .path')" && -z "$(new_issue)" ]]; then
  pass "the labelled issue of the workflow: a comment, no new issue, no label request"
else fail "labelled issue: rc=$rc out=$OUT err=$ERR"; fi

# With a label, an issue of the bot with the marker but without the label is
# not the issue of the workflow.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, ['"$(issue 7 "$BOT" "$MARK")"']], '"$COMMENT7"', '"$NEW"'}'
if [[ $rc -eq 0 && -z "$(comments)" && -n "$(new_issue)" ]]; then
  pass "identity: an issue without the label is not used"
else fail "identity label: rc=$rc comments=[$(comments)] out=$OUT"; fi

# The token cannot make the label: exit 1, and no issue.
run_case '{"POST /repos/o/r/labels": [403, {"message": "Resource not accessible by integration"}],
           "GET /repos/o/r/issues": [200, []], '"$NEW"'}'
if [[ $rc -eq 1 && "$ERR" == *"make the label ci-red:upstream-sync: HTTP 403"* &&
  -z "$(req 'select(.method == "POST" and .path == "/repos/o/r/issues") | .path')" ]]; then
  pass "a refused label create exits 1 before the issue"
else fail "label 403: rc=$rc err=$ERR"; fi

# The label read fails with another status: exit 1, and no write.
run_case '{"GET '"$LPATH"'": [500, {"message": "Server Error"}]}'
if [[ $rc -eq 1 && "$ERR" == *"read the label ci-red:upstream-sync: HTTP 500"* &&
  -z "$(req 'select(.method == "POST") | .path')" ]]; then
  pass "a failed label read exits 1 and writes nothing"
else fail "label read 500: rc=$rc err=$ERR"; fi
unset LABEL LPATH

# The inputs: no token, no marker, a marker that is not one HTML comment.
# Each exits 1 before any request.
for c in "GH_TOKEN=|GH_TOKEN is not set" "ISSUE_MARKER=|ISSUE_MARKER must be" \
  "ISSUE_MARKER=<!-- two words -->|ISSUE_MARKER must be" "ISSUE_MARKER=marker|ISSUE_MARKER must be"; do
  printf '{}' >"$WORK/scenario.json"
  : >"$WORK/requests.jsonl"
  rc=0
  env GH_TOKEN=test-token GITHUB_REPOSITORY=o/r GITHUB_API_URL="$API" ISSUE_MARKER="$MARK" "${c%%|*}" \
    "$SCRIPT" t "$WORK/body.md" >/dev/null 2>"$WORK/err" || rc=$?
  if [[ $rc -eq 1 && "$(cat "$WORK/err")" == *"${c#*|}"* && ! -s "$WORK/requests.jsonl" ]]; then
    pass "input ${c%%|*}: exit 1 without a request"
  else fail "input ${c%%|*}: rc=$rc err=$(cat "$WORK/err")"; fi
done

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
