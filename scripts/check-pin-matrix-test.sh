#!/usr/bin/env bash
# Test of check-pin-matrix.sh with a stubbed `gh` and a local git repository.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=0 GIT_CONFIG_KEY_1=maintenance.auto GIT_CONFIG_VALUE_1=false
r="$w/r"; git init -q "$r"; git -C "$r" config user.email t@t; git -C "$r" config user.name t
mkdir -p "$r/apps/ai-factory/manifests" "$w/bin"
k="$r/apps/ai-factory/manifests/kustomization.yaml"
printf 'resources:\n  - https://github.com/Majowka/ai-software-factory//agents?ref=%s\nimages:\n  - newTag: %s\n' "$(printf 'a%.0s' {1..40})" "$(printf 'b%.0s' {1..40})" > "$k"
echo x > "$r/other.txt"
git -C "$r" add -A; git -C "$r" commit -qm base; base="$(git -C "$r" rev-parse HEAD)"; root="$base"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */issues/*) echo "$LABELS" ;;
  */statuses*) echo "$STATE" ;;
esac
STUB
chmod +x "$w/bin/gh"
run() { (cd "$r" && PATH="$w/bin:$PATH" BASE_SHA="$base" HEAD_SHA="${HEAD_SHA:-abc}" PR_NUMBER=1 REPO=o/r LABELS="${LABELS:-}" STATE="${STATE:-none|}" POLL_S=1 WAIT_S="${WAIT_S:-3}" NONE_GRACE_S="${NONE_GRACE_S:-2}" PIN_MATRIX_MODE="${MODE:-observe}" bash "$here/check-pin-matrix.sh" 2>&1); }
fail() { echo "FAIL: $*" >&2; exit 1; }
echo y >> "$r/other.txt"; git -C "$r" commit -qam other
STATE='failure|matrix FAILED: review/opencode' run >/dev/null || fail "refused a PR that does not change the pin"
sed -i "s/a\{40\}/$(printf 'c%.0s' {1..40})/" "$k"; git -C "$r" commit -qam bump
out="$(STATE='failure|matrix FAILED: x' MODE=observe run)" || fail "observe: a red matrix must not block"
grep -q "matrix FAILED: x" <<<"$out" || fail "observe must report the red cells: $out"
out="$(STATE='failure|matrix FAILED: review/opencode' MODE=enforce run)" && fail "pin bump with a red matrix passed"
grep -q 'review/opencode' <<<"$out" || fail "the cells are not named: $out"
STATE='error|x' MODE=enforce run >/dev/null && fail "errored matrix passed"
STATE='success|matrix ok' run >/dev/null || fail "green matrix refused"
STATE='failure|x' LABELS="a matrix-skip" run >/dev/null || fail "matrix-skip ignored"
# no status: observe passes after the grace, enforce fails after the wait
STATE='none|' MODE=observe run >/dev/null || fail "observe: no status must pass"
STATE='none|' MODE=enforce run >/dev/null && fail "enforce: no status passed"
# pending: observe passes only after the whole wait, enforce fails
s0=$(date +%s); out="$(STATE='pending|matrix running' MODE=observe run)" || fail "observe: pending must pass"
[ $(( $(date +%s) - s0 )) -lt 2 ] || fail "observe must not wait on pending"
STATE='pending|matrix running' MODE=enforce run >/dev/null && fail "enforce: pending after the wait passed"
# digest-only bump is a pin change too
git -C "$r" reset -q --hard "$base"; printf '  - digest: sha256:x\n' >> "$k"; git -C "$r" commit -qam digest
STATE='failure|x' MODE=enforce run >/dev/null && fail "digest bump with a red matrix passed"
# newTag-only bump, indented and as an unindented list item
git -C "$r" reset -q --hard "$base"; sed -i "s/b\{40\}/$(printf 'd%.0s' {1..40})/" "$k"; git -C "$r" commit -qam tag
STATE='failure|x' MODE=enforce run >/dev/null && fail "newTag-only bump with a red matrix passed"
git -C "$r" reset -q --hard "$base"; sed -i 's/^  - newTag:/- newTag:/' "$k"; git -C "$r" commit -qam style
sed -i "s/b\{40\}/$(printf 'e%.0s' {1..40})/" "$k"; git -C "$r" commit -qam tag2
STATE='failure|x' MODE=enforce run >/dev/null && fail "unindented '- newTag:' bump with a red matrix passed"
# a base commit that is not in the clone: fail, never pass
(cd "$r" && PATH="$w/bin:$PATH" BASE_SHA=0000000000000000000000000000000000000001 HEAD_SHA=abc PR_NUMBER=1 REPO=o/r LABELS= STATE='success|x' bash "$here/check-pin-matrix.sh" >/dev/null 2>&1) && fail "an unreadable diff passed"
# diverged history: the base side advanced with a pin change that the PR branch does not have; `base..HEAD` would read it as a revert
# of the PR, `base...HEAD` (merge-base) must not
git -C "$r" reset -q --hard "$base"; side="$(git -C "$r" rev-parse --abbrev-ref HEAD)"
echo z >> "$r/other.txt"; git -C "$r" commit -qam side-other
git -C "$r" switch -q -c main-advanced "$base"
sed -i "s/a\{40\}/$(printf 'f%.0s' {1..40})/" "$k"; git -C "$r" commit -qam pin-on-main
base="$(git -C "$r" rev-parse HEAD)"; git -C "$r" switch -q "$side"
STATE='failure|x' MODE=enforce run >/dev/null || fail "diverged base: a PR that does not change the pin was gated"
sed -i "s/b\{40\}/$(printf '1%.0s' {1..40})/" "$k"; git -C "$r" commit -qam real-bump
STATE='failure|x' MODE=enforce run >/dev/null && fail "diverged base: a real pin change with a red matrix passed"
# the CI checkout: BASE_SHA is older than the main that GitHub merged the PR head into, and that main has a new pin
merge_case() { # $1 = file the PR changes
  git -C "$r" switch -q --detach "$root"; git -C "$r" switch -q -C pr
  if [ "$1" = pin ]; then sed -i "s/b\{40\}/$(printf '2%.0s' {1..40})/" "$k"; else echo pr >> "$r/other.txt"; fi
  git -C "$r" commit -qam pr; prhead="$(git -C "$r" rev-parse HEAD)"
  git -C "$r" switch -q -C main-new "$root"; sed -i "s/a\{40\}/$(printf '3%.0s' {1..40})/" "$k"; git -C "$r" commit -qam pin-on-main
  git -C "$r" merge -q --no-ff -m merge pr
}
git -C "$r" switch -q --detach "$root"; base="$root"
merge_case other; HEAD_SHA="$prhead" STATE='failure|x' MODE=enforce run >/dev/null || fail "stale base on the merge commit: a PR that does not change the pin was gated"
merge_case pin; HEAD_SHA="$prhead" STATE='failure|x' MODE=enforce run >/dev/null && fail "stale base on the merge commit: a real pin change passed"
echo "ok: check-pin-matrix.sh"
