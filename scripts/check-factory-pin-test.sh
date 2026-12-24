#!/usr/bin/env bash
# Test of check-factory-pin.sh against a local factory repo.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
w="$(mktemp -d)"
# git's background gc / maintenance (started after a commit or clone) can still write into the repository while it is removed:
# "rm: cannot remove .git: Directory not empty". Switch it off and retry the removal.
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=gc.auto GIT_CONFIG_VALUE_0=0 GIT_CONFIG_KEY_1=maintenance.auto GIT_CONFIG_VALUE_1=false
cleanup() { local i; for i in 1 2 3 4 5; do rm -rf "$w" 2>/dev/null && return 0; sleep 1; done; rm -rf "$w" || true; }
trap cleanup EXIT
f="$w/factory"; git init -q "$f"; git -C "$f" config user.email t@t; git -C "$f" config user.name t
mkdir -p "$f/.github/workflows" "$f/agents/skills" "$f/tekton"
echo 'on:
  push:
    paths: [agents/Dockerfile, agents/skills/**, .github/workflows/agent-image.yml]' > "$f/.github/workflows/agent-image.yml"
c() { git -C "$f" add -A; git -C "$f" commit -qm "$1"; git -C "$f" rev-parse HEAD; }
echo a > "$f/agents/Dockerfile"; a="$(c image)"
echo b > "$f/tekton/x.yaml"; b="$(c config-only)"
echo c > "$f/agents/skills/s.md"; d="$(c skill)"
mk() { # <ref1> <ref2> <tag> [pin-ref annotation, default ref1]
  cat > "$w/k.yaml" <<YAML
resources:
  - https://github.com/Majowka/ai-software-factory//agents?ref=$1
  - https://github.com/Majowka/ai-software-factory//tekton?ref=$2
images:
  - name: ghcr.io/majowka/factory-agent
    newTag: $3
patches:
  - patch: |-
      spec:
        template:
          metadata:
            annotations:
              ai-factory/pin-ref: "${4:-$1}"
YAML
}
# fake registry: file://<dir>/<tag>; curl reports 000 for file://, so a stub curl answers by the file's presence
mkdir -p "$w/bin" "$w/reg"
cat > "$w/bin/curl" <<'SH'
#!/usr/bin/env bash
url="${*: -1}"; if [ -e "${url#file://}" ]; then printf 200; else printf 404; fi
SH
chmod +x "$w/bin/curl"; touch "$w/reg/$a" "$w/reg/$b"
run() { PATH="$w/bin:$PATH" IMAGE_TOKEN_URL="" IMAGE_MANIFEST_URL="file://$w/reg" KUSTOMIZATION="$w/k.yaml" FACTORY_REPO="$f" bash "$here/check-factory-pin.sh" 2>&1; }
ok() { out="$(run)" || { echo "FAIL: refused: $*: $out" >&2; exit 1; }; }
bad() { if out="$(run)"; then echo "FAIL: allowed: $1" >&2; exit 1; fi; grep -q "$2" <<<"$out" || { echo "FAIL: wrong reason for $1: $out" >&2; exit 1; }; }
mk "$b" "$b" "$a"; ok "config-only change after the image"
mk "$a" "$a" "$a"; ok "same commit"
mk "$d" "$d" "$a"; bad "a skill changed after the image" "files that build the agent image"
mk "$b" "$d" "$a"; bad "two different refs" "different refs"
mk "$a" "$a" "$b"; bad "newTag newer than ref" "not an ancestor"
mk "$b" "$b" "$a" "$a"; bad "pin-ref annotation differs from the ref" "must equal the ?ref="
rm "$w/reg/$a"; mk "$a" "$a" "$a"; bad "tag without an image" "not in the registry"
echo "ok: check-factory-pin.sh"
