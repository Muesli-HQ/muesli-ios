#!/bin/bash
# Run from a trusted checkout, or from the default-branch workflow with two scoped tokens.
set -euo pipefail
repo=Muesli-HQ/muesli-ios
private=Muesli-HQ/muesli-private-ci
run=${1:?Supply the public CI run ID}
[[ "$run" =~ ^[1-9][0-9]*$ ]]
private_gh() {
  if [[ -n "${PRIVATE_TOKEN:-}" ]]; then
    GH_TOKEN="$PRIVATE_TOKEN" gh "$@"
  else
    gh "$@"
  fi
}
data=$(gh api "repos/$repo/actions/runs/$run")
jq -e '.path == ".github/workflows/ci.yml" and .event == "pull_request" and
  .actor.login == "pHequals7" and .triggering_actor.login == "pHequals7" and
  .head_repository.full_name == "Muesli-HQ/muesli-ios" and
  (.pull_requests | length) == 1 and .status != "completed"' <<<"$data" >/dev/null || exit 0
pr=$(jq -er '.pull_requests[0].number' <<<"$data")
attempt=$(jq -er '.run_attempt' <<<"$data")
head=$(jq -er '.head_sha' <<<"$data")
eligible() {
  gh api "repos/$repo/pulls/$pr" | jq -e --arg head "$head" '
    .state == "open" and .base.ref == "main" and .user.login == "pHequals7" and
    .head.repo.full_name == "Muesli-HQ/muesli-ios" and .head.sha == $head and
    any(.labels[]; .name == "self-host")' >/dev/null
}
eligible || exit 0
# Bind the result to the merge checked by this attempt, even if main advanced.
for ((i=0; i<36; i++)); do
  job=$(gh api "repos/$repo/actions/runs/$run/attempts/$attempt/jobs" |
    jq -r '.jobs[] | select(.name == "build") |
      [.status, (first(.steps[]? | select(.status == "in_progress") | .name | select(startswith("Verify M5 merge "))) // "")] | @tsv')
  IFS=$'\t' read -r state step <<<"$job" || true
  [[ "$state" != completed ]] || exit 0
  if [[ "$state" == in_progress && "$step" == "Verify M5 merge "* ]]; then break; fi
  sleep 10
done
merge=${step#Verify M5 merge }
[[ "$state" == in_progress && "$merge" =~ ^[a-f0-9]{40}$ ]]
[[ "$(gh api "repos/$repo/git/commits/$merge" --jq '.parents[1].sha')" == "$head" ]]
request="$run-$attempt"
status() {
  gh api -X POST "repos/$repo/statuses/$merge" -f state="$1" -f context="ios-m5/$run/$attempt" \
    -f target_url="https://github.com/$repo/actions/runs/$run/attempts/$attempt" >/dev/null
}
current() {
  eligible && [[ "$(gh api "repos/$repo/git/ref/pull/$pr/merge" --jq .object.sha)" == "$merge" ]]
}
status pending
trap 'status failure' ERR
current || { status failure; exit 1; }
title="iOS M5 $request $merge"
find_run() {
  private_gh run list -R "$private" --workflow pr-ios.yml --limit 100 --json databaseId,displayTitle,event,headBranch |
    jq -r --arg title "$title" 'first(.[] | select(.displayTitle == $title and .event == "workflow_dispatch" and
      .headBranch == "main") | .databaseId) // ""'
}
id=$(find_run)
if [[ -z "$id" ]]; then
  private_gh workflow run pr-ios.yml -R "$private" --ref main \
    -f "pr=$pr" -f "revision=$merge" -f "request=$request" >/dev/null
fi
echo "Requested M5 tests of PR #$pr at $merge"
for ((i=0; i<255; i++)); do
  [[ -n "$id" ]] || id=$(find_run)
  if [[ -n "$id" ]]; then
    result=$(private_gh api "repos/$private/actions/runs/$id" --jq '.conclusion // ""')
    if [[ -n "$result" ]]; then
      trap - ERR
      if [[ "$result" == success ]] && current &&
          private_gh api "repos/$private/actions/runs/$id/jobs" |
            jq -e 'any(.jobs[]; .conclusion == "success" and any(.steps[];
              .name == "Build and run iOS unit and UI tests" and .conclusion == "success"))' >/dev/null; then
        status success
        exit 0
      fi
      status failure
      exit 1
    fi
  fi
  sleep 20
done
status failure
exit 1
