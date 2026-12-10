#!/usr/bin/env bash
# open-issue_test.sh: tests for open-issue.sh against a local stub of the
# GitHub REST API (python3, no network).
#
#   kubehz/open-issue_test.sh
#
# The stub records each request (method, path, Authorization header, JSON
# body). The tests read the records back: a request that never arrived, or
# arrived with the wrong body, fails.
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

# run_case <scenario json> [api]: runs the script against the stub; sets rc,
# OUT, ERR. LABEL, when set, is the third argument of the script.
run_case() {
  printf '%s' "$1" >"$WORK/scenario.json"
  : >"$WORK/requests.jsonl"
  rc=0
  GH_TOKEN=test-token GITHUB_REPOSITORY=o/r GITHUB_API_URL="${2:-$API}" \
    "$SCRIPT" "upstream-sync: conflict" "$WORK/body.md" ${LABEL:+"$LABEL"} >"$WORK/out" 2>"$WORK/err" || rc=$?
  OUT=$(cat "$WORK/out")
  ERR=$(cat "$WORK/err")
}
req() { jq -r "$1" "$WORK/requests.jsonl"; }

# No open issue with the title: a new issue with the exact title and body.
run_case '{"GET /repos/o/r/issues": [200, [{"number": 3, "title": "other"}, {"number": 4, "title": "upstream-sync: conflict", "pull_request": {}}]],
           "POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]}'
if [[ $rc -eq 0 && "$OUT" == "opened https://example.test/o/r/issues/9" ]]; then pass "opens an issue and prints its URL"; else fail "open: rc=$rc out=$OUT err=$ERR"; fi
if [[ "$(req 'select(.method == "POST") | .body.title')" == "upstream-sync: conflict" &&
  "$(req 'select(.method == "POST") | .body.body')" == "$(cat "$WORK/body.md")" ]]; then
  pass "the issue arrives with the exact title and body"
else fail "the issue arrived with another title or body"; fi
if [[ "$(req '.auth' | sort -u)" == "Bearer test-token" ]]; then pass "every request carries the token"; else fail "a request without the token"; fi
if [[ -z "$(req 'select(.path | contains("/labels")) | .path')" && "$(req 'select(.method == "POST") | .body | has("labels")')" == false ]]; then
  pass "without a label: no label request and no labels in the issue"
else fail "a label request or labels without a label argument"; fi

# An open issue with the same title: a comment, no new issue.
run_case '{"GET /repos/o/r/issues": [200, [{"number": 7, "title": "upstream-sync: conflict"}]],
           "POST /repos/o/r/issues/7/comments": [201, {"html_url": "https://example.test/o/r/issues/7#c1"}]}'
if [[ $rc -eq 0 && "$OUT" == *"#7"* ]]; then pass "comments on the open issue with the same title"; else fail "comment: rc=$rc out=$OUT err=$ERR"; fi
if [[ "$(req 'select(.method == "POST") | .path')" == "/repos/o/r/issues/7/comments" &&
  "$(req 'select(.method == "POST") | .body.body')" == "$(cat "$WORK/body.md")" ]]; then
  pass "the comment arrives on issue 7 with the body"
else fail "the comment went elsewhere or lost the body"; fi

# The open issue with the same title is on page 2: the search follows the pages.
full_page=$(jq -cn '[range(100) | {number: (1000 + .), title: "other"}]')
run_case '{"GET /repos/o/r/issues#page=1": [200, '"${full_page}"'],
           "GET /repos/o/r/issues#page=2": [200, [{"number": 7, "title": "upstream-sync: conflict"}]],
           "POST /repos/o/r/issues/7/comments": [201, {"html_url": "https://example.test/o/r/issues/7#c2"}]}'
if [[ $rc -eq 0 && "$OUT" == *"#7"* && "$(req 'select(.method == "GET") | .path' | grep -c 'page=2')" -eq 1 ]]; then
  pass "finds the open issue on page 2 and comments on it"
else fail "page 2: rc=$rc out=$OUT err=$ERR"; fi

# The token cannot write issues: exit 1 and a loud error with the API message.
run_case '{"GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [403, {"message": "Resource not accessible by integration"}]}'
if [[ $rc -eq 1 && "$ERR" == *"::error"*"HTTP 403"*"Resource not accessible by integration"* ]]; then
  pass "a refused issue exits 1 with the status and the API message"
else fail "403: rc=$rc err=$ERR"; fi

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

# The label exists: the new issue carries it, and no label is made.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]}'
if [[ $rc -eq 0 && "$(req 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels | tojson')" == '["ci-red:upstream-sync"]' &&
  -z "$(req 'select(.method == "POST" and .path == "/repos/o/r/labels") | .path')" &&
  "$(head -n1 "$WORK/requests.jsonl" | jq -r '.method + " " + .path')" == "GET $LPATH" ]]; then
  pass "an existing label: read first, then the new issue carries it"
else fail "existing label: rc=$rc out=$OUT err=$ERR"; fi

# The label is missing: the script makes it, then opens the issue with it.
run_case '{"POST /repos/o/r/labels": [201, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]}'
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
           "GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]}'
if [[ $rc -eq 0 && "$OUT" == "opened https://example.test/o/r/issues/9" ]]; then
  pass "a 422 on the label create (made by another run) is a pass"
else fail "label 422: rc=$rc out=$OUT err=$ERR"; fi

# An open issue with the same title: the comment, then the label on that issue.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, [{"number": 7, "title": "upstream-sync: conflict"}]],
           "POST /repos/o/r/issues/7/comments": [201, {"html_url": "https://example.test/o/r/issues/7#c3"}],
           "POST /repos/o/r/issues/7/labels": [200, [{"name": "ci-red:upstream-sync"}]]}'
if [[ $rc -eq 0 && "$OUT" == "commented on the open issue #7: https://example.test/o/r/issues/7#c3" &&
  "$(req 'select(.path == "/repos/o/r/issues/7/labels") | .body | tojson')" == '{"labels":["ci-red:upstream-sync"]}' &&
  -z "$(req 'select(.method == "POST" and .path == "/repos/o/r/issues") | .path')" ]]; then
  pass "an open issue: the comment, then the label on that issue, no new issue"
else fail "label on the open issue: rc=$rc out=$OUT err=$ERR"; fi

# The token cannot make the label: exit 1, and no issue.
run_case '{"POST /repos/o/r/labels": [403, {"message": "Resource not accessible by integration"}],
           "GET /repos/o/r/issues": [200, []],
           "POST /repos/o/r/issues": [201, {"number": 9, "html_url": "https://example.test/o/r/issues/9"}]}'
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

# The label cannot go on the open issue: exit 1 with the API message.
run_case '{"GET '"$LPATH"'": [200, {"name": "ci-red:upstream-sync"}],
           "GET /repos/o/r/issues": [200, [{"number": 7, "title": "upstream-sync: conflict"}]],
           "POST /repos/o/r/issues/7/comments": [201, {"html_url": "https://example.test/o/r/issues/7#c4"}],
           "POST /repos/o/r/issues/7/labels": [403, {"message": "Resource not accessible by integration"}]}'
if [[ $rc -eq 1 && "$ERR" == *"add the label ci-red:upstream-sync to issue #7: HTTP 403"* ]]; then
  pass "a refused label on the open issue exits 1"
else fail "label on the issue 403: rc=$rc err=$ERR"; fi
unset LABEL LPATH

# No token: exit 1 before any request.
printf '{}' >"$WORK/scenario.json"
: >"$WORK/requests.jsonl"
rc=0
GH_TOKEN="" GITHUB_REPOSITORY=o/r GITHUB_API_URL="$API" "$SCRIPT" t "$WORK/body.md" >/dev/null 2>"$WORK/err" || rc=$?
if [[ $rc -eq 1 && "$(cat "$WORK/err")" == *"GH_TOKEN is not set"* && ! -s "$WORK/requests.jsonl" ]]; then
  pass "no token exits 1 without a request"
else fail "no token: rc=$rc"; fi

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
