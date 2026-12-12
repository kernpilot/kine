#!/usr/bin/env bash
# sync-upstream.sh: merge a newer upstream kine release tag into main, as
# kubehz/MERGE-GUIDE.md says. An upstream sync is a merge, never a rebase.
#
#   kubehz/sync-upstream.sh v0.17.9             # makes sync/v0.17.9: main + the merge of the tag
#   kubehz/sync-upstream.sh --no-test v0.17.9   # the merge and the checks, no Go
#
# The test job of the kubehz-upstream-sync workflow runs it each week with
# the newest upstream release tag. The tests run upstream code, so that job
# has no write token. When the script exits 0, the job keeps the merge
# commit as a git bundle. The publish job checks it (kubehz/verify-sync.sh),
# then pushes sync/<tag> and opens a pull request into main.
#
# Checks after a clean merge:
#   markers  the marker lines of the patches (KUBEHZ-PATCH <id> BEGIN and
#            KUBEHZ-PATCH <id> END) are the same as on main: the same ids,
#            the same count of each.
#   ours     the files of the fork (kubehz/, benchmarks/ and each kubehz_*
#            file) are the same as on main. Upstream does not change them.
# Tests (not with --no-test): kubehz/run-unit-steps.sh runs the run: steps
# of the unit-tests job of .github/workflows/unit.yml on the merged tree.
# These are the Go tests with CGO_ENABLED=1 and 0, and the kubehz guards of
# P2 to P6. Their PostgreSQL parts need KINE_TEST_PGSQL_DSN.
#
# What the script does not do: it does not resolve a conflict, it does not
# run benchmarks/verify-patches.sh, and it does not change CHANGELOG.md or
# MERGE-GUIDE.md. A person does these steps (MERGE-GUIDE.md).
#
# Exit 0: sync/<tag> exists locally, and the checks and the tests passed.
# Exit 2: the merge has a conflict. The script stops the merge
#         (git merge --abort). The report lists the files, and the patch ids
#         that main has in each file. Resolve by hand with the rules of
#         MERGE-GUIDE.md.
# Exit 3: the merge has no conflict, but a check or a test failed. Do not
#         push the branch.
# Other:  an error (git, a bad tag, a tag that main has already).
#
# Environment:
#   BASE_REF     the branch to merge into, as a full ref (default:
#                refs/remotes/origin/main; a full ref, so that a tag or a
#                branch with a similar name cannot shadow it)
#   UPSTREAM     the upstream repository URL (default: k3s-io/kine)
#   SYNC_REPORT  a file. The script adds a markdown summary to it (the
#                workflow puts it into the issue or the pull request).
# The backticks in single quotes are markdown code spans for the report.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TEST=true
NEW_TAG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-test) TEST=false ;;
    -h | --help) sed -n '5,6p' "$0" | sed 's/^#   //'; exit 0 ;;
    -*) echo "sync-upstream: unknown flag $1" >&2; exit 1 ;;
    *) NEW_TAG="$1" ;;
  esac
  shift
done
[[ "$NEW_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  { echo "sync-upstream: give an upstream release tag vX.Y.Z, not '${NEW_TAG}'" >&2; exit 1; }
cd "$(git rev-parse --show-toplevel)"

REPORT="${SYNC_REPORT:-}"
STAGE="setup"
WORK=$(mktemp -d)
report() { if [[ -n "$REPORT" ]]; then printf '%s\n' "$@" >>"$REPORT"; fi; }
on_exit() {
  local rc=$?
  rm -rf "$WORK"
  if [[ $rc -ne 0 && $rc -ne 2 && $rc -ne 3 ]]; then
    report "" "The sync script failed with exit ${rc} in the stage: ${STAGE}. Read the job log."
  fi
}
trap on_exit EXIT

BASE_REF="${BASE_REF:-refs/remotes/origin/main}"
# The name of the branch, for the report.
BASE_NAME="${BASE_REF#refs/remotes/}"
BASE_NAME="${BASE_NAME#origin/}"
UPSTREAM="${UPSTREAM:-https://github.com/k3s-io/kine.git}"
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM"
git fetch --quiet upstream "refs/tags/${NEW_TAG}:refs/tags/${NEW_TAG}"
git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null ||
  { echo "sync-upstream: no ${BASE_REF}; run git fetch origin" >&2; exit 1; }
if git merge-base --is-ancestor "refs/tags/${NEW_TAG}" "$BASE_REF"; then
  echo "sync-upstream: ${BASE_REF} already has ${NEW_TAG}" >&2
  exit 1
fi
TAG_SHA=$(git rev-parse "refs/tags/${NEW_TAG}^{commit}")
BRANCH="sync/${NEW_TAG}"

STAGE="merge"
git checkout -q -B "$BRANCH" "$BASE_REF"
msg="$WORK/message"
cat >"$msg" <<EOF
Merge upstream kine ${NEW_TAG} (${TAG_SHA:0:7}) into main

kubehz/sync-upstream.sh made this merge (kubehz/MERGE-GUIDE.md). The
merge had no conflict. The KUBEHZ-PATCH markers and the files of the fork
are the same as on main.

Land it as a merge commit, never as a squash: a squash loses the upstream
ancestry.
EOF
if ! git -c rerere.enabled=false merge --quiet --no-ff --no-edit -F "$msg" "refs/tags/${NEW_TAG}"; then
  mapfile -t conflicted < <(git diff --name-only --diff-filter=U)
  if [[ ${#conflicted[@]} -eq 0 ]]; then
    git merge --abort 2>/dev/null || true
    echo "sync-upstream: the merge failed without a conflict" >&2
    exit 1
  fi
  lines=()
  for path in "${conflicted[@]}"; do
    ids=$(git show "${BASE_REF}:${path}" 2>/dev/null |
      grep -oE 'KUBEHZ-PATCH [[:alnum:]_-]+ BEGIN' | awk '{print $2}' | sort -u | paste -sd, - || true)
    if [[ -n "$ids" ]]; then
      lines+=("- \`${path}\` (the patches on main in this file: ${ids//,/, })")
    else
      lines+=("- \`${path}\`")
    fi
  done
  git merge --abort
  echo "CONFLICT: the merge of ${NEW_TAG} into ${BASE_REF} conflicts in:" >&2
  printf '  %s\n' "${conflicted[@]}" >&2
  report "The merge of upstream \`${NEW_TAG}\` (\`${TAG_SHA:0:12}\`) into \`${BASE_NAME}\` has a conflict in these files:" "" \
    "${lines[@]}" "" \
    "Resolve it by hand. Follow kubehz/MERGE-GUIDE.md (\"Rules for resolving a conflict here\"):" "" \
    "1. \`git fetch origin && git fetch upstream --tags\`" \
    "2. \`git checkout -b ${BRANCH} origin/main && git merge --no-ff ${NEW_TAG}\`" \
    "3. Resolve each file with the rules of MERGE-GUIDE.md, then run the gates and \`benchmarks/verify-patches.sh\`." \
    "4. Open the pull request. It lands as a merge commit, never as a squash."
  exit 2
fi

STAGE="checks"
failed=()
markers() { git grep -h -o -E 'KUBEHZ-PATCH [[:alnum:]_-]+ (BEGIN|END)' "$1" -- . | sort | uniq -c || true; }
if ! diff <(markers "$BASE_REF") <(markers HEAD) >&2; then
  echo "sync-upstream: CHECK FAILED: the KUBEHZ-PATCH markers differ from ${BASE_REF} (< main, > merge)" >&2
  failed+=("the KUBEHZ-PATCH markers differ from main (count of each id; the job log has the diff)")
fi
mapfile -t changed < <(git diff --name-only "$BASE_REF" HEAD -- kubehz benchmarks ':(glob)**/kubehz_*')
if [[ ${#changed[@]} -gt 0 ]]; then
  echo "sync-upstream: CHECK FAILED: the merge changes files of the fork:" >&2
  printf '  %s\n' "${changed[@]}" >&2
  failed+=("the merge changes files of the fork: $(printf '`%s` ' "${changed[@]}")")
fi

if [[ ${#failed[@]} -eq 0 && "$TEST" == true ]]; then
  STAGE="test"
  failed_steps="$WORK/failed-steps"
  if ! FAILED_STEPS="$failed_steps" "$HERE/run-unit-steps.sh" .github/workflows/unit.yml unit-tests; then
    while IFS= read -r name; do failed+=("the unit.yml step failed: ${name}"); done <"$failed_steps"
    [[ -s "$failed_steps" ]] || failed+=("kubehz/run-unit-steps.sh could not run the unit.yml steps (the job log says why)")
  fi
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  report "The merge of upstream \`${NEW_TAG}\` into \`${BASE_NAME}\` has no conflict, but a check failed. Nothing was pushed." "" \
    "$(printf -- '- %s\n' "${failed[@]}")" "" \
    "Do the merge by hand (kubehz/MERGE-GUIDE.md), and find the cause on that branch: \`kubehz/sync-upstream.sh ${NEW_TAG}\` makes the same merge and runs the same checks."
  exit 3
fi

STAGE="done"
tested="the tests were not run (--no-test)"
[[ "$TEST" != true ]] || tested="the run: steps of the unit-tests job of unit.yml passed on the merged tree"
report "kubehz/sync-upstream.sh merged upstream \`${NEW_TAG}\` (\`${TAG_SHA:0:12}\`) into \`${BASE_NAME}\` on branch \`${BRANCH}\`." "" \
  "- The merge has no conflict." \
  "- The KUBEHZ-PATCH markers and the files of the fork are the same as on main." \
  "- ${tested^}." \
  "- Upstream commits in the merge: $(git rev-list --count "${BASE_REF}..refs/tags/${NEW_TAG}")."
echo "OK: ${BRANCH} = ${BASE_REF} + the merge of ${NEW_TAG}; ${tested}"
