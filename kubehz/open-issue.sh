#!/usr/bin/env bash
# open-issue.sh: open a GitHub issue. When an open issue with the same title
# exists, add a comment to it instead, so a weekly failure does not open a new
# issue each week. The kubehz-upstream-sync workflow calls it. The script uses only
# curl and jq against the REST API, so kubehz/open-issue_test.sh can run it
# against a local stub. hack/kubehz/open-issue.sh in kernpilot/kubermatic has
# the same code: a fix in one belongs in the other.
#
#   GH_TOKEN=<token> GITHUB_REPOSITORY=<owner>/<repo> \
#     kubehz/open-issue.sh "<title>" <body file> [<label>]
#
# With a label, the script first makes the label when the repository does not
# have it. Then it puts the label on the new issue, or adds it to the open
# issue with the same title. The kubehz-upstream-sync workflow gives each issue that
# needs a hand the label ci-red:upstream-sync: the issue watch of the kubehz ops
# agent matches the labels ci-red:<name>.
#
# Exit 0: the issue or the comment exists. The script prints its URL.
# Exit 1: an API call failed. The script prints the HTTP status and the API
#         message as a workflow error annotation (`::error::`).
set -euo pipefail

title="${1:?open-issue: give the issue title}"
body_file="${2:?open-issue: give the body file}"
label="${3:-}"
[[ -r "$body_file" ]] || { echo "::error title=open-issue::cannot read the body file ${body_file}" >&2; exit 1; }
[[ -n "${GH_TOKEN:-}" ]] || { echo "::error title=open-issue::GH_TOKEN is not set" >&2; exit 1; }
[[ -n "${GITHUB_REPOSITORY:-}" ]] || { echo "::error title=open-issue::GITHUB_REPOSITORY is not set (owner/repo)" >&2; exit 1; }
api="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# call <method> <url> [json file]: the response body goes to $tmp/out, the
# HTTP status to stdout (000 when curl cannot connect).
call() {
  local args=(-sS -o "$tmp/out" -w '%{http_code}' -X "$1"
    -H "Authorization: Bearer ${GH_TOKEN}"
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28')
  [[ -z "${3:-}" ]] || args+=(-H 'Content-Type: application/json' --data-binary "@$3")
  : >"$tmp/out"
  curl "${args[@]}" "$2" 2>"$tmp/err" || echo 000
}
# expect <status> <wanted> <what>: fail loudly when the status is not wanted.
expect() {
  [[ "$1" == "$2" ]] && return 0
  local why
  why=$(jq -r '.message? // empty' "$tmp/out" 2>/dev/null || true)
  [[ -n "$why" ]] || why=$(cat "$tmp/err" "$tmp/out" 2>/dev/null | head -c 300 | tr '\n' ' ')
  echo "::error title=open-issue::cannot $3: HTTP $1, want $2. ${why}" >&2
  exit 1
}

# ensure_label: make the label when the repository does not have it. A 422 on
# the create is a label that another run made after the read: that is a pass.
ensure_label() {
  local status
  status=$(call GET "${api}/labels/$(jq -rn --arg l "$label" '$l | @uri')")
  case "${status: -3}" in
    200) return 0 ;;
    404) ;;
    *) expect "${status: -3}" 200 "read the label ${label}" ;;
  esac
  jq -n --arg name "$label" \
    '{name: $name, color: "d73a4a", description: "A kubehz workflow needs a hand: the kubehz ops agent watches this label."}' \
    >"$tmp/label.json"
  status=$(call POST "${api}/labels" "$tmp/label.json")
  [[ "${status: -3}" == 422 ]] || expect "${status: -3}" 201 "make the label ${label}"
}
[[ -z "$label" ]] || ensure_label

# Search the open issues page by page (100 per page). The search stops at
# the first match or at a page that is not full. It reads at most 10 pages: with
# more than 1000 open issues, a match past them is not found, and a new issue
# opens.
number=""
for page in 1 2 3 4 5 6 7 8 9 10; do
  status=$(call GET "${api}/issues?state=open&per_page=100&page=${page}")
  expect "${status: -3}" 200 "list the open issues of ${GITHUB_REPOSITORY} (page ${page})"
  number=$(jq -r --arg t "$title" '[.[] | select(.pull_request == null and .title == $t)][0].number // empty' "$tmp/out")
  [[ -z "$number" && "$(jq 'length' "$tmp/out")" -ge 100 ]] || break
done

if [[ -n "$number" ]]; then
  jq -n --rawfile body "$body_file" '{body: $body}' >"$tmp/payload.json"
  status=$(call POST "${api}/issues/${number}/comments" "$tmp/payload.json")
  expect "${status: -3}" 201 "comment on issue #${number}"
  url=$(jq -r '.html_url' "$tmp/out")
  if [[ -n "$label" ]]; then
    jq -n --arg label "$label" '{labels: [$label]}' >"$tmp/labels.json"
    status=$(call POST "${api}/issues/${number}/labels" "$tmp/labels.json")
    expect "${status: -3}" 200 "add the label ${label} to issue #${number}"
  fi
  echo "commented on the open issue #${number}: ${url}"
else
  jq -n --arg title "$title" --rawfile body "$body_file" --arg label "$label" \
    '{title: $title, body: $body} + (if $label == "" then {} else {labels: [$label]} end)' >"$tmp/payload.json"
  status=$(call POST "${api}/issues" "$tmp/payload.json")
  expect "${status: -3}" 201 "open an issue"
  echo "opened $(jq -r '.html_url' "$tmp/out")"
fi
