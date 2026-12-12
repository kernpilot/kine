#!/usr/bin/env bash
# verify-sync.sh: check the merge commit that the test job of the
# kubehz-upstream-sync workflow made, before the publish job pushes it.
# The test job ran upstream code, so the publish job does not trust what it
# got from it. The publish job has the write token, so it must not run code
# of the merged tree either: this script reads git objects only. It does not
# check out the merge, and it runs no file of it.
#
#   kubehz/verify-sync.sh <tag> <bundle> <commit> <base commit>
#
# <bundle> is the git bundle of the test job, with refs/heads/sync/<tag>.
# <commit> is the merge commit, as the test job reported it. <base commit>
# is the commit of main that the state job read before the test job started.
# The state job runs no upstream code, so this commit is trusted; the test
# job merged into it.
#
# The checks:
#   1. The ref refs/heads/sync/<tag> of the bundle is <commit>.
#   2. <commit> has two parents. The first is <base commit> itself (an older
#      commit of main does not pass: that merge would miss the later changes
#      of the fork), and <base commit> is a commit of BASE_REF. The second is
#      the commit of the upstream tag <tag>, which the script reads from
#      upstream itself.
#   3. The tree of <commit> is the tree that `git merge-tree` makes from the
#      two parents, and that merge has no conflict. So the commit has no
#      change other than the merge.
#   4. The files of the fork (kubehz/, benchmarks/ and each kubehz_* file)
#      are the same as in <base commit>.
#
# The output names paths of the merged tree, which come from upstream. Each
# line is escaped as in kubehz/open-issue.sh (%, CR and LF as %25, %0D and
# %0A), so a path cannot start a workflow command or a new line in an issue.
# The commit is then in refs/kubehz-sync/tested, and the tag commit in
# refs/kubehz-sync/tag.
# Exit 0: all checks pass. Exit 1: a check failed, or an error. The script
#         prints the reason.
# Environment:
#   BASE_REF  the branch of the merge, as a full ref (default:
#             refs/remotes/origin/main; a full ref, so that a tag or a
#             branch with a similar name cannot shadow it)
#   UPSTREAM  the upstream repository URL (default: k3s-io/kine)
set -euo pipefail

esc() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() {
  echo "verify-sync: FAILED: $(esc "$*")" >&2
  exit 1
}
# gitout: the first lines of the error output of the last git command.
gitout() { head -c 500 "$tmp/err" 2>/dev/null || true; }
tag="${1:-}"
bundle="${2:-}"
want="${3:-}"
base_commit="${4:-}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "give an upstream release tag vX.Y.Z, not '${tag}'"
[[ -r "$bundle" ]] || fail "cannot read the bundle '${bundle}'"
[[ "$want" =~ ^[0-9a-f]{40}$ ]] || fail "the commit of the test job is not a full commit id: '${want}'"
[[ "$base_commit" =~ ^[0-9a-f]{40}$ ]] || fail "the base commit is not a full commit id: '${base_commit}'"
cd "$(git rev-parse --show-toplevel)"
BASE_REF="${BASE_REF:-refs/remotes/origin/main}"
UPSTREAM="${UPSTREAM:-https://github.com/k3s-io/kine.git}"
git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null || fail "no ${BASE_REF}; fetch it first"

# The tag, from upstream: not from the test job.
git fetch --quiet --no-tags "$UPSTREAM" "+refs/tags/${tag}:refs/kubehz-sync/tag" 2>"$tmp/err" ||
  fail "cannot fetch the tag ${tag} from ${UPSTREAM}: $(gitout)"
tag_commit=$(git rev-parse -q --verify "refs/kubehz-sync/tag^{commit}") || fail "the tag ${tag} is not a commit"

# 1. The bundle. Its prerequisites (the base commit and the tag commit) must
# be here. fsck rejects a malformed object.
git bundle verify -q "$bundle" >/dev/null 2>&1 || fail "the bundle is not valid here (a prerequisite commit is missing, or the file is broken)"
git -c fetch.fsckObjects=true fetch --quiet --no-tags "$bundle" "+refs/heads/sync/${tag}:refs/kubehz-sync/tested" 2>"$tmp/err" ||
  fail "the bundle has no valid refs/heads/sync/${tag}: $(gitout)"
got=$(git rev-parse refs/kubehz-sync/tested)
[[ "$got" == "$want" ]] || fail "the bundle has the commit ${got}, but the test job reported ${want}"
[[ "$(git cat-file -t "$got")" == commit ]] || fail "${got} is not a commit"

# 2. The parents.
read -r -a line <<<"$(git rev-list --parents -n 1 "$got")"
[[ ${#line[@]} -eq 3 ]] || fail "the commit has $((${#line[@]} - 1)) parents; the merge has 2"
p1="${line[1]}"
p2="${line[2]}"
[[ "$p1" == "$base_commit" ]] || fail "the first parent is ${p1}, but the base of this run is ${base_commit}"
git merge-base --is-ancestor "$p1" "$BASE_REF" || fail "the first parent ${p1} is not a commit of ${BASE_REF}"
[[ "$p2" == "$tag_commit" ]] || fail "the second parent is ${p2}, but upstream ${tag} is ${tag_commit}"

# 3. The tree.
mrc=0
expected=$(git merge-tree --write-tree --no-messages "$p1" "$p2" 2>/dev/null) || mrc=$?
[[ $mrc -eq 0 ]] || fail "git merge-tree of the two parents has a conflict or an error (exit ${mrc}); a clean merge has none"
expected="${expected%%$'\n'*}"
tree=$(git rev-parse "${got}^{tree}")
if [[ "$tree" != "$expected" ]]; then
  echo "verify-sync: the paths that differ from the merge of the two parents:" >&2
  n=0
  while IFS= read -r -d '' st && IFS= read -r -d '' path; do
    n=$((n + 1))
    if [[ $n -le 50 ]]; then echo "  ${st} $(esc "$path")" >&2; fi
  done < <(git diff --no-renames --name-status -z "$expected" "$tree")
  fail "the tree of the commit is not the merge of its two parents"
fi

# 4. The files of the fork.
changed=()
while IFS= read -r -d '' path; do changed+=("$path"); done < <(git diff --name-only -z "$p1" "$got" -- kubehz benchmarks ':(glob)**/kubehz_*')
[[ ${#changed[@]} -eq 0 ]] || fail "the merge changes files of the fork: ${changed[*]:0:20}"

echo "verify-sync: OK: ${got} is the merge of ${p1:0:12} (the base of this run, ${BASE_REF}) and ${p2:0:12} (upstream ${tag}), with no other change; the files of the fork are the same"
