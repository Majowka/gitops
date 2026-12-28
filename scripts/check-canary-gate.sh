#!/usr/bin/env bash
# Gate of a factory pin on the smoke run (CronJob factory-canary of Majowka/ai-software-factory writes the commit status `factory/canary`
# on the default branch of this repository). A PR that changes the pin (a ?ref= or the newTag of the agent image in
# apps/ai-factory/manifests/kustomization.yaml) is refused while the newest `factory/canary` status on the base commit is failure or error,
# unless the PR has the label `canary-skip` (a pin that fixes the failure). No status (the canary is not running yet), success and pending pass:
# this is the observation stage of the gate. Compare against HEAD_SHA (the PR head), not the GitHub merge-ref checkout,
# which can contain unrelated base-branch changes. Env: BASE_SHA, HEAD_SHA, PR_NUMBER, REPO, GH_TOKEN.
set -euo pipefail
k=apps/ai-factory/manifests/kustomization.yaml
base="${BASE_SHA:?BASE_SHA}"
head="${HEAD_SHA:-HEAD}"
diff="$(git diff "$base" "$head" -U0 -- "$k")"
pin_changed="$(printf '%s\n' "$diff" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' | grep -E '(\?ref=[0-9a-f]{40}|newTag:)' || true)"
[ -n "$pin_changed" ] || { echo "ok: the PR does not change the factory pin, no canary gate"; exit 0; }
labels="$(gh api "repos/${REPO:?REPO}/issues/${PR_NUMBER:?PR_NUMBER}" --jq '[.labels[].name] | join(" ")' 2>/dev/null || { echo "warning: could not read the labels of the PR, canary-skip not honoured" >&2; true; })"
case " $labels " in *" canary-skip "*) echo "ok: label canary-skip, the canary gate is skipped"; exit 0 ;; esac
state="$(gh api "repos/$REPO/commits/$base/statuses?per_page=100" --jq '[.[] | select(.context == "factory/canary")] | sort_by(.created_at) | last | .state // "none"')"
case "$state" in
  failure|error) echo "FAIL: the newest factory/canary status on the base commit is $state: fix the factory first, or label the PR canary-skip for the pin that fixes it" >&2; exit 1 ;;
  *) echo "ok: factory/canary on the base commit: $state" ;;
esac
