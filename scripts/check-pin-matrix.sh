#!/usr/bin/env bash
# Gate of a factory pin on the matrix step x engine (CronJob factory-pin-gate of Majowka/ai-software-factory, agents/canary/pin-gate.sh): BEFORE merge the
# controller runs a small probe of every step (plan, implement, review, fix, ci-fix) on every engine with the candidate image and configuration of this
# pull request and writes the commit status `factory/pin-matrix` on its head commit. This script, a step of the required check `kustomize`, waits for it:
#   success -> pass; failure / error -> mode `observe`: warning, pass; mode `enforce`: FAIL (the description names the cells); no status or pending for WAIT_S -> mode `observe`: pass with a warning,
#   mode `enforce`: FAIL. A pull request that does not change the pin passes at once. The label `matrix-skip` skips the gate (the pin that fixes a red one).
# Background: 2026-12-19 review x OpenCode Go broke (asf#726) because the path had not run for 7 days; no test of the pin ran every step on every real engine.
# Env: BASE_SHA, HEAD_SHA (head commit of the PR: where the status is), PR_NUMBER, REPO, GH_TOKEN; PIN_MATRIX_MODE (observe|enforce, default observe),
# WAIT_S (default 2400), NONE_GRACE_S (observe: how long to wait for the first status, default 240), POLL_S (default 30).
set -euo pipefail
k=apps/ai-factory/manifests/kustomization.yaml
base="${BASE_SHA:?BASE_SHA}"; head_sha="${HEAD_SHA:?HEAD_SHA}"
mode="${PIN_MATRIX_MODE:-observe}"; wait_s="${WAIT_S:-2400}"; grace_s="${NONE_GRACE_S:-240}"; poll_s="${POLL_S:-30}"
# In CI, HEAD is the merge commit GitHub builds (main at the time of the event + the PR head) and BASE_SHA can be older than that main:
# then both `base HEAD` and `base...HEAD` show main's own pins as the PR's. On that merge commit the PR's change is HEAD^1..HEAD.
# Any other HEAD: from the merge-base with BASE_SHA.
range="$base...HEAD"
[ "$(git rev-parse -q --verify HEAD^2 || true)" != "${HEAD_SHA:?HEAD_SHA}" ] || range="HEAD^1..HEAD"
# a failed diff (base object not fetched) must not read as "no pin change": the gate fails instead of passing what it never examined
diff_out="$(git diff "$range" -U0 -- "$k")" || { echo "FAIL: git diff $range failed: the pin change cannot be examined" >&2; exit 1; }
pin_changed="$(printf '%s\n' "$diff_out" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' | grep -E '(\?ref=[0-9a-f]{40}|newTag:|digest:)' || true)"
[ -n "$pin_changed" ] || { echo "ok: the PR does not change the factory pin, no matrix gate"; exit 0; }
labels="$(gh api "repos/${REPO:?REPO}/issues/${PR_NUMBER:?PR_NUMBER}" --jq '[.labels[].name] | join(" ")' 2>/dev/null || { echo "warning: could not read the labels of the PR, matrix-skip not honoured" >&2; true; })"
case " $labels " in *" matrix-skip "*) echo "ok: label matrix-skip, the matrix gate is skipped"; exit 0 ;; esac
start="$(date +%s)"; seen_pending=""
while :; do
  line="$(gh api "repos/$REPO/commits/$head_sha/statuses?per_page=100" --jq '[.[] | select(.context == "factory/pin-matrix")] | first | (.state // "none") + "|" + (.description // "")' 2>/dev/null || echo "none|")"
  state="${line%%|*}"; desc="${line#*|}"
  case "$state" in
    success) echo "ok: factory/pin-matrix on $head_sha: $desc"; exit 0 ;;
    failure|error)
      # pure observation (the probe of the matrix is not proven yet): a red matrix is reported, it blocks nothing
      if [ "$mode" = observe ]; then echo "warning: factory/pin-matrix on $head_sha is $state: $desc (observation stage: not blocking)"; exit 0; fi
      echo "FAIL: factory/pin-matrix on $head_sha is $state: $desc. Fix the factory first (the cells are in the log of CronJob factory-pin-gate), or label the PR matrix-skip for the pin that fixes it" >&2; exit 1 ;;
    pending) seen_pending=1 ;;
  esac
  now="$(date +%s)"; waited=$((now - start))
  # pure observation: one read, no waiting (a pin must not sit behind probes that are still running)
  if [ "$mode" = observe ]; then echo "warning: factory/pin-matrix on $head_sha is '$state' (observation stage: not waiting, not blocking)"; exit 0; fi
  # observe: a controller that never answers must not hold every pin for the whole wait
  if [ "$mode" = observe ] && [ -z "$seen_pending" ] && [ "$waited" -ge "$grace_s" ]; then
    echo "warning: no factory/pin-matrix status after ${waited}s (observation stage: the controller is not running yet): pass"; exit 0
  fi
  if [ "$waited" -ge "$wait_s" ]; then
    if [ "$mode" = observe ]; then echo "warning: factory/pin-matrix still '$state' after ${waited}s (observation stage): pass"; exit 0; fi
    echo "FAIL: factory/pin-matrix is '$state' after ${waited}s: the matrix did not finish; the pin is not merged without a green status" >&2; exit 1
  fi
  echo "waiting for factory/pin-matrix on $head_sha (now: $state, ${waited}s of ${wait_s}s)"; sleep "$poll_s"
done
