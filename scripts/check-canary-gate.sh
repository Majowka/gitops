#!/usr/bin/env bash
# Gate of a factory pin on the smoke run (CronJob factory-canary of Majowka/ai-software-factory writes the commit status `factory/canary`
# on the default branch of this repository). A PR that changes the pin (a ?ref= or the newTag of the agent image in
# apps/ai-factory/manifests/kustomization.yaml) is refused while the newest `factory/canary` status on the base commit is failure or error,
# unless the PR has the label `canary-skip` (a pin that fixes the failure). No status (the canary is not running yet), success and pending pass:
# this is the observation stage of the gate. Env: BASE_SHA, HEAD_SHA, PR_NUMBER, REPO, GH_TOKEN; BASE_REF (default origin/main).
set -euo pipefail
k=apps/ai-factory/manifests/kustomization.yaml
base="${BASE_SHA:?BASE_SHA}"
# In CI, HEAD is the merge commit GitHub builds (main at the time of the event + the PR head) and BASE_SHA can be older than that main:
# then both `base HEAD` and `base...HEAD` show main's own pins as the PR's. On that merge commit the PR's change is HEAD^1..HEAD.
# Any other HEAD: from the merge-base with BASE_SHA.
range="$base...HEAD"
[ "$(git rev-parse -q --verify HEAD^2 || true)" != "${HEAD_SHA:?HEAD_SHA}" ] || range="HEAD^1..HEAD"
# a failed diff (base object not fetched) must not read as "no pin change": the gate fails instead of passing what it never examined
diff_out="$(git diff "$range" -U0 -- "$k")" || { echo "FAIL: git diff $range failed: the pin change cannot be examined" >&2; exit 1; }
pin_changed="$(printf '%s\n' "$diff_out" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' | grep -E '(\?ref=[0-9a-f]{40}|newTag:)' || true)"
[ -n "$pin_changed" ] || { echo "ok: the PR does not change the factory pin, no canary gate"; exit 0; }
labels="$(gh api "repos/${REPO:?REPO}/issues/${PR_NUMBER:?PR_NUMBER}" --jq '[.labels[].name] | join(" ")' 2>/dev/null || { echo "warning: could not read the labels of the PR, canary-skip not honoured" >&2; true; })"
case " $labels " in *" canary-skip "*) echo "ok: label canary-skip, the canary gate is skipped"; exit 0 ;; esac
state="$(gh api "repos/$REPO/commits/$base/statuses?per_page=100" --jq '[.[] | select(.context == "factory/canary")] | sort_by(.created_at) | last | .state // "none"')"
case "$state" in
  failure|error) echo "FAIL: the newest factory/canary status on the base commit is $state: fix the factory first, or label the PR canary-skip for the pin that fixes it" >&2; exit 1 ;;
  *) echo "ok: factory/canary on the base commit: $state" ;;
esac
