#!/usr/bin/env bash
# Test of check-canary-gate.sh with a stubbed `gh` and a local git repository.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=0 GIT_CONFIG_KEY_1=maintenance.auto GIT_CONFIG_VALUE_1=false
r="$w/r"; git init -q "$r"; git -C "$r" config user.email t@t; git -C "$r" config user.name t
mkdir -p "$r/apps/ai-factory/manifests" "$w/bin"
k="$r/apps/ai-factory/manifests/kustomization.yaml"
printf 'resources:\n  - https://github.com/Majowka/ai-software-factory//agents?ref=%s\nimages:\n  - newTag: %s\n' "$(printf 'a%.0s' {1..40})" "$(printf 'b%.0s' {1..40})" > "$k"
echo x > "$r/other.txt"
git -C "$r" add -A; git -C "$r" commit -qm base; base="$(git -C "$r" rev-parse HEAD)"
cat > "$w/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */issues/*) echo "$LABELS" ;;
  */statuses*) echo "$STATE" ;;
esac
STUB
chmod +x "$w/bin/gh"
run() { (cd "$r" && PATH="$w/bin:$PATH" BASE_SHA="$base" HEAD_SHA="${TEST_HEAD_SHA:-HEAD}" PR_NUMBER=1 REPO=o/r LABELS="${LABELS:-}" STATE="${STATE:-none}" bash "$here/check-canary-gate.sh" 2>&1); }
fail() { echo "FAIL: $*" >&2; exit 1; }
echo y >> "$r/other.txt"; git -C "$r" commit -qam other
STATE=failure run >/dev/null || fail "refused a PR that does not change the pin"
sed -i "s/a\{40\}/$(printf 'c%.0s' {1..40})/" "$k"; git -C "$r" commit -qam bump
STATE=failure run >/dev/null && fail "pin bump after a failed canary passed"
STATE=failure TEST_HEAD_SHA=not-a-commit run >/dev/null 2>&1 && fail "gate failed open for an unresolvable HEAD_SHA"
STATE=error run >/dev/null && fail "pin bump after an errored canary passed"
STATE=success run >/dev/null || fail "pin bump after a good canary refused"
STATE=none run >/dev/null || fail "pin bump without any canary status refused"
STATE=pending run >/dev/null || fail "pin bump with a pending canary refused"
STATE=failure LABELS="x canary-skip" run >/dev/null || fail "canary-skip ignored"
# only the newTag changes (also as an unindented list item: "- newTag:" must not hide from the gate)
git -C "$r" reset -q --hard "$base"; echo y >> "$r/other.txt"; git -C "$r" commit -qam other
sed -i "s/b\{40\}/$(printf 'd%.0s' {1..40})/" "$k"; git -C "$r" commit -qam tag
STATE=failure run >/dev/null && fail "newTag-only bump after a failed canary passed"
git -C "$r" reset -q --hard "$base"; sed -i 's/^  - newTag:/- newTag:/' "$k"; git -C "$r" commit -qam style
sed -i "s/b\{40\}/$(printf 'e%.0s' {1..40})/" "$k"; git -C "$r" commit -qam tag2
STATE=failure run >/dev/null && fail "bump of an unindented '- newTag:' after a failed canary passed"
# GitHub checks out a synthetic merge ref. A pin changed on the base branch after BASE_SHA
# must not make an unrelated PR look like a factory-pin PR.
git -C "$r" reset -q --hard "$base"
git -C "$r" switch -q -c pr-head
echo z >> "$r/other.txt"; git -C "$r" commit -qam 'PR changes another file'
pr_head="$(git -C "$r" rev-parse HEAD)"
git -C "$r" switch -q -c main-updated "$base"
sed -i "s/a\{40\}/$(printf 'f%.0s' {1..40})/" "$k"; git -C "$r" commit -qam 'base branch changes factory pin'
git -C "$r" merge -q --no-ff pr-head -m 'synthetic merge ref'
STATE=failure TEST_HEAD_SHA="$pr_head" run >/dev/null || fail "unrelated PR was gated by a base-branch pin change in the merge ref"
echo "ok: check-canary-gate.sh"
