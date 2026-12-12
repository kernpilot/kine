#!/usr/bin/env bash
# open-issue.sh: keep one open issue for a workflow. When the workflow has an
# open issue, the script adds a comment to it. Else it opens a new issue. So
# a failure that comes back each week does not open a new issue each week.
# The kubehz-upstream-sync workflow calls it. The script uses only curl and
# jq against the REST API, so kubehz/open-issue_test.sh can run it against a
# local stub.
#
#   GH_TOKEN=<token> GITHUB_REPOSITORY=<owner>/<repo> ISSUE_MARKER='<!-- <name> -->' \
#     kubehz/open-issue.sh "<title>" <body file> [<label>]
#
# The issue of the workflow is an open issue (not a pull request) for which
# all of these are true:
#   - its author is ISSUE_AUTHOR (default github-actions[bot], the author of
#     each issue that GITHUB_TOKEN opens);
#   - the first line of its body is ISSUE_MARKER, a hidden HTML comment
#     (<!-- name -->; the name has letters, digits and . _ : / -);
#   - it has the label, when the call gives one.
# The title does not count. A person can open an issue with the same title,
# or copy the marker: the script does not use that issue, because its
# author is not ISSUE_AUTHOR. Give the same title on each call. A new issue
# gets the title, the label, and a body that starts with the marker line.
#
# With a label, the script first makes the label when the repository does
# not have it. A maintainer watches the label.
#
# Exit 0: the issue or the comment exists. The script prints its URL.
# Exit 1: an API call failed, or an input is wrong. The script prints the
#         reason as a workflow error annotation (`::error::`). The text in
#         the annotation is escaped, so a message from the API cannot start
#         another workflow command.
set -euo pipefail

# esc <text>: the text for the message of a workflow command. The runner
# reads %25, %0D and %0A there as %, CR and LF. So a CR or an LF in the text
# cannot end the annotation and start a new command on the next line.
esc() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}
die() {
  echo "::error title=open-issue::$(esc "$*")" >&2
  exit 1
}

title="${1:?open-issue: give the issue title}"
body_file="${2:?open-issue: give the body file}"
label="${3:-}"
marker="${ISSUE_MARKER:-}"
author="${ISSUE_AUTHOR:-github-actions[bot]}"
[[ -r "$body_file" ]] || die "cannot read the body file ${body_file}"
[[ -n "${GH_TOKEN:-}" ]] || die "GH_TOKEN is not set"
[[ -n "${GITHUB_REPOSITORY:-}" ]] || die "GITHUB_REPOSITORY is not set (owner/repo)"
marker_re='^<!-- [A-Za-z0-9._:/-]+ -->$'
[[ "$marker" =~ $marker_re ]] || die "ISSUE_MARKER must be one hidden HTML comment such as <!-- name -->, not '${marker}'"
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
  die "cannot $3: HTTP $1, want $2. ${why}"
}
uri() { jq -rn --arg v "$1" '$v | @uri'; }

# ensure_label: make the label when the repository does not have it. A 422 on
# the create is a label that another run made after the read: that is a pass.
ensure_label() {
  local status
  status=$(call GET "${api}/labels/$(uri "$label")")
  case "${status: -3}" in
    200) return 0 ;;
    404) ;;
    *) expect "${status: -3}" 200 "read the label ${label}" ;;
  esac
  jq -n --arg name "$label" \
    '{name: $name, color: "d73a4a", description: "A workflow needs a hand. A maintainer watches this label."}' \
    >"$tmp/label.json"
  status=$(call POST "${api}/labels" "$tmp/label.json")
  [[ "${status: -3}" == 422 ]] || expect "${status: -3}" 201 "make the label ${label}"
}
[[ -z "$label" ]] || ensure_label

# Search the open issues page by page (100 per page, the oldest first; with a
# label, only the issues with the label). The search stops at the first
# match or at a page that is not full. It reads at most 10 pages: past them,
# a match is not found, and a new issue opens.
query="state=open&sort=created&direction=asc&per_page=100"
[[ -z "$label" ]] || query+="&labels=$(uri "$label")"
number=""
for page in 1 2 3 4 5 6 7 8 9 10; do
  status=$(call GET "${api}/issues?${query}&page=${page}")
  expect "${status: -3}" 200 "list the open issues of ${GITHUB_REPOSITORY} (page ${page})"
  number=$(jq -r --arg author "$author" --arg marker "$marker" --arg label "$label" '
    [.[] | select(.pull_request == null
      and .user.login? == $author
      and ((((.body // "") + "\n") | split("\n") | .[0] | rtrimstr("\r")) == $marker)
      and ($label == "" or any(.labels[]?; .name? == $label)))
    ][0].number // empty' "$tmp/out")
  [[ -z "$number" && "$(jq 'length' "$tmp/out")" -ge 100 ]] || break
done

if [[ -n "$number" ]]; then
  jq -n --rawfile body "$body_file" '{body: $body}' >"$tmp/payload.json"
  status=$(call POST "${api}/issues/${number}/comments" "$tmp/payload.json")
  expect "${status: -3}" 201 "comment on issue #${number}"
  echo "commented on the open issue #${number}: $(jq -r '.html_url' "$tmp/out")"
else
  jq -n --arg title "$title" --arg marker "$marker" --rawfile body "$body_file" --arg label "$label" \
    '{title: $title, body: ($marker + "\n\n" + $body)} + (if $label == "" then {} else {labels: [$label]} end)' \
    >"$tmp/payload.json"
  status=$(call POST "${api}/issues" "$tmp/payload.json")
  expect "${status: -3}" 201 "open an issue"
  echo "opened $(jq -r '.html_url' "$tmp/out")"
fi
