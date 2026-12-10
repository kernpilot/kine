#!/usr/bin/env bash
# run-unit-steps.sh: run the run: steps of one job of a workflow file here,
# in order, as the runner runs them: bash -e, with the env: of the step. The
# upstream sync runs the unit-tests job of .github/workflows/unit.yml on the
# merged tree, so a sync passes the same tests as a pull request.
#
#   kubehz/run-unit-steps.sh [<workflow file>] [<job>]
#   kubehz/run-unit-steps.sh --list [<workflow file>] [<job>]   # print the steps, run nothing
#
# Defaults: .github/workflows/unit.yml and unit-tests.
#
# The script does not start the services of the job. Set KINE_TEST_PGSQL_DSN
# to a PostgreSQL first: the kubehz P2, P3 and P6 steps need it. A step with
# uses: (it sets up the runner) is skipped. The script stops before it runs
# any step when a step has a key that it cannot do as the runner does (if:,
# shell:, working-directory:, continue-on-error:), or when a run: block or an
# env: value has a ${{ }} expression.
#
# FAILED_STEPS, when set, is a file: the script writes the name of each
# failed step to it, one per line.
#
# Exit 0: each step passed. Exit 1: a step failed (the script runs the other
#         steps, and prints the names of the failed steps).
# Exit 2: the script cannot run the job (see above), or the job has no run:
#         step. Needs yq v4 (mikefarah) and jq.
set -euo pipefail

LIST=false
if [[ "${1:-}" == --list ]]; then LIST=true; shift; fi
WF="${1:-.github/workflows/unit.yml}"
export J="${2:-unit-tests}"
command -v yq >/dev/null || { echo "run-unit-steps: needs yq v4 (mikefarah)" >&2; exit 2; }
[[ -r "$WF" ]] || { echo "run-unit-steps: cannot read ${WF}" >&2; exit 2; }
n=$(yq '.jobs[strenv(J)].steps | length' "$WF")
[[ "$n" =~ ^[0-9]+$ && "$n" -gt 0 ]] || { echo "run-unit-steps: ${WF} has no job ${J} with steps" >&2; exit 2; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The first pass reads and checks every step. Nothing runs until all pass.
names=()
for ((i = 0; i < n; i++)); do
  export I="$i"
  name=$(yq '.jobs[strenv(J)].steps[env(I)].name // ("step " + (env(I) | tostring))' "$WF")
  if [[ "$(yq '.jobs[strenv(J)].steps[env(I)] | has("run")' "$WF")" != true ]]; then
    continue
  fi
  bad=$(yq -o=json '.jobs[strenv(J)].steps[env(I)] | keys' "$WF" |
    jq -r '.[] | select(IN("name", "id", "run", "env", "timeout-minutes") | not)' | paste -sd, -)
  if [[ -n "$bad" ]]; then
    echo "run-unit-steps: the step '${name}' has keys that this script cannot do as the runner does: ${bad}" >&2
    exit 2
  fi
  yq '.jobs[strenv(J)].steps[env(I)].run' "$WF" >"$tmp/step-$i.sh"
  yq -o=json '.jobs[strenv(J)].steps[env(I)].env // {}' "$WF" |
    jq -r 'to_entries[] | "\(.key)=\(.value)"' >"$tmp/env-$i"
  # shellcheck disable=SC2016 # the text to find, not an expansion
  if grep -qF '${{' "$tmp/step-$i.sh" "$tmp/env-$i"; then
    echo "run-unit-steps: the step '${name}' has a \${{ }} expression; this script cannot evaluate it" >&2
    exit 2
  fi
  names[i]="$name"
done
[[ ${#names[@]} -gt 0 ]] || { echo "run-unit-steps: the job ${J} has no run: step" >&2; exit 2; }

if [[ "$LIST" == true ]]; then
  for i in "${!names[@]}"; do
    printf '%s' "${names[i]}"
    if [[ -s "$tmp/env-$i" ]]; then printf ' [%s]' "$(paste -sd' ' "$tmp/env-$i")"; fi
    printf '\n'
  done
  exit 0
fi

failed=()
for i in "${!names[@]}"; do
  mapfile -t envs <"$tmp/env-$i"
  echo "::group::${names[i]}"
  rc=0
  env "${envs[@]}" bash --noprofile --norc -e "$tmp/step-$i.sh" || rc=$?
  echo "::endgroup::"
  if [[ $rc -ne 0 ]]; then
    echo "::error title=run-unit-steps::the step '${names[i]}' failed with exit ${rc}"
    failed+=("${names[i]}")
  fi
done
if [[ ${#failed[@]} -gt 0 ]]; then
  if [[ -n "${FAILED_STEPS:-}" ]]; then printf '%s\n' "${failed[@]}" >"$FAILED_STEPS"; fi
  echo "run-unit-steps: ${#failed[@]} of ${#names[@]} steps failed:" >&2
  printf '  %s\n' "${failed[@]}" >&2
  exit 1
fi
echo "run-unit-steps: the ${#names[@]} run: steps of ${J} passed"
