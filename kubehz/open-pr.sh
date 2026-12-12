#!/usr/bin/env bash
# open-pr.sh: open a pull request from a branch of this repository into a
# base branch. When an open pull request from that branch into that base
# exists, the script prints its URL and changes nothing. The
# kubehz-upstream-sync workflow calls it. Like kubehz/open-issue.sh, it uses
# only curl and jq against the REST API.
#
#   GH_TOKEN=<token> GITHUB_REPOSITORY=<owner>/<repo> \
#     kubehz/open-pr.sh <head branch> <base branch> "<title>" <body file>
#
# Exit 0: the pull request exists. The script prints "opened <url>" or
#         "open <url>", and writes the number to PR_NUMBER_FILE when that is
#         set.
# Exit 1: an API call failed. The script prints the HTTP status and the API
#         message as a workflow error annotation (`::error::`), escaped as
#         in open-issue.sh. GitHub refuses a pull request from GITHUB_TOKEN
#         with 403 while the setting "Allow GitHub Actions to create and
#         approve pull requests" is off.
set -euo pipefail

# esc <text>: the text for the message of a workflow command (%, CR and LF
# escaped), so a message from the API cannot start another command.
esc() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

head="${1:?open-pr: give the head branch}"
base="${2:?open-pr: give the base branch}"
title="${3:?open-pr: give the title}"
body_file="${4:?open-pr: give the body file}"
[[ -r "$body_file" ]] || { echo "::error title=open-pr::cannot read the body file ${body_file}" >&2; exit 1; }
[[ -n "${GH_TOKEN:-}" ]] || { echo "::error title=open-pr::GH_TOKEN is not set" >&2; exit 1; }
[[ -n "${GITHUB_REPOSITORY:-}" ]] || { echo "::error title=open-pr::GITHUB_REPOSITORY is not set (owner/repo)" >&2; exit 1; }
api="${GITHUB_API_URL:-https://api.github.com}/repos/${GITHUB_REPOSITORY}"
owner="${GITHUB_REPOSITORY%%/*}"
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
  why=$(jq -r '[.message?, (.errors? // [] | .[] | .message? // empty)] | map(select(. != null)) | join("; ")' "$tmp/out" 2>/dev/null || true)
  [[ -n "$why" ]] || why=$(cat "$tmp/err" "$tmp/out" 2>/dev/null | head -c 300 | tr '\n' ' ')
  echo "::error title=open-pr::$(esc "cannot $3: HTTP $1, want $2. ${why}")" >&2
  exit 1
}
uri() { jq -rn --arg v "$1" '$v | @uri'; }

status=$(call GET "${api}/pulls?state=open&head=$(uri "${owner}:${head}")&base=$(uri "$base")&per_page=100")
expect "${status: -3}" 200 "list the open pull requests from ${head}"
number=$(jq -r '[.[] | select(.head.ref == $h and .base.ref == $b)][0].number // empty' --arg h "$head" --arg b "$base" "$tmp/out")
if [[ -n "$number" ]]; then
  url=$(jq -r --argjson n "$number" '.[] | select(.number == $n) | .html_url' "$tmp/out")
  echo "open ${url}"
else
  jq -n --arg title "$title" --arg head "$head" --arg base "$base" --rawfile body "$body_file" \
    '{title: $title, head: $head, base: $base, body: $body}' >"$tmp/payload.json"
  status=$(call POST "${api}/pulls" "$tmp/payload.json")
  expect "${status: -3}" 201 "open a pull request from ${head} into ${base}"
  number=$(jq -r '.number' "$tmp/out")
  echo "opened $(jq -r '.html_url' "$tmp/out")"
fi
if [[ -n "${PR_NUMBER_FILE:-}" ]]; then printf '%s\n' "$number" >"$PR_NUMBER_FILE"; fi
