#!/usr/bin/env bash
# Test of check-factory-pin.sh against a local factory repo.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$(mktemp -d)"; trap 'rm -rf "$w"' EXIT
f="$w/factory"; git init -q "$f"; git -C "$f" config user.email t@t; git -C "$f" config user.name t
mkdir -p "$f/.github/workflows" "$f/agents/skills" "$f/tekton"
echo 'on:
  push:
    paths: [agents/Dockerfile, agents/skills/**, .github/workflows/agent-image.yml]' > "$f/.github/workflows/agent-image.yml"
c() { git -C "$f" add -A; git -C "$f" commit -qm "$1"; git -C "$f" rev-parse HEAD; }
echo a > "$f/agents/Dockerfile"; a="$(c image)"
echo b > "$f/tekton/x.yaml"; b="$(c config-only)"
echo c > "$f/agents/skills/s.md"; d="$(c skill)"
mk() { # <ref1> <ref2> <tag>
  cat > "$w/k.yaml" <<YAML
resources:
  - https://github.com/Majowka/ai-software-factory//agents?ref=$1
  - https://github.com/Majowka/ai-software-factory//tekton?ref=$2
images:
  - name: ghcr.io/majowka/factory-agent
    newTag: $3
YAML
}
run() { KUSTOMIZATION="$w/k.yaml" FACTORY_REPO="$f" bash "$here/check-factory-pin.sh" 2>&1; }
ok() { out="$(run)" || { echo "FAIL: refused: $*: $out" >&2; exit 1; }; }
bad() { if out="$(run)"; then echo "FAIL: allowed: $1" >&2; exit 1; fi; grep -q "$2" <<<"$out" || { echo "FAIL: wrong reason for $1: $out" >&2; exit 1; }; }
mk "$b" "$b" "$a"; ok "config-only change after the image"
mk "$a" "$a" "$a"; ok "same commit"
mk "$d" "$d" "$a"; bad "a skill changed after the image" "files that build the agent image"
mk "$b" "$d" "$a"; bad "two different refs" "different refs"
mk "$a" "$a" "$b"; bad "newTag newer than ref" "not an ancestor"
echo "ok: check-factory-pin.sh"
