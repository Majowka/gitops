#!/usr/bin/env bash
# Consistency of the AI factory pin (apps/ai-factory/manifests/kustomization.yaml):
#   1. every remote base of Majowka/ai-software-factory has the same ?ref=
#      and the ai-factory/pin-ref annotation of the run-dispatcher pod template equals it (the Deployment rolls on every pin)
#   2. the agent image tag (newTag) is an ancestor of (or equal to) that ref, and no file that triggers the image build
#      (the `paths:` of .github/workflows/agent-image.yml at the ref) changed between newTag and ref: otherwise the pinned
#      config (agents/, tekton/) expects an image that was never built from the same code (config of #239 on an older image).
# Env: KUSTOMIZATION (default apps/ai-factory/manifests/kustomization.yaml), FACTORY_REPO (URL or local path of the factory repo).
set -euo pipefail
k="${KUSTOMIZATION:-apps/ai-factory/manifests/kustomization.yaml}"
repo="${FACTORY_REPO:-https://github.com/Majowka/ai-software-factory}"
refs="$(grep -oE 'Majowka/ai-software-factory//[^ ?]+\?ref=[0-9a-f]{40}' "$k" | sed -E 's/.*ref=//' | sort -u)"
[ -n "$refs" ] || { echo "FAIL: no ai-software-factory ?ref= in $k" >&2; exit 1; }
[ "$(wc -l <<<"$refs")" = 1 ] || { echo "FAIL: the remote bases have different refs: $(tr '\n' ' ' <<<"$refs")" >&2; exit 1; }
ref="$refs"
pin_ref="$(sed -nE 's/^ *ai-factory\/pin-ref: *"?([0-9a-f]{40})"?.*/\1/p' "$k" | sort -u)"
[ "$pin_ref" = "$ref" ] || { echo "FAIL: the ai-factory/pin-ref annotation of run-dispatcher (${pin_ref:-missing}) must equal the ?ref= ($ref): the Deployment would not restart and keep sourcing the old scripts" >&2; exit 1; }
tag="$(awk '/name: ghcr.io\/majowka\/factory-agent/ {f=1; next} f && /newTag:/ {print $2; exit}' "$k")"
[[ "$tag" =~ ^[0-9a-f]{40}$ ]] || { echo "FAIL: no newTag (40 hex) for ghcr.io/majowka/factory-agent in $k" >&2; exit 1; }
w="$(mktemp -d)"
cleanup() { local i; for i in 1 2 3 4 5; do rm -rf "$w" 2>/dev/null && return 0; sleep 1; done; rm -rf "$w" || true; }
trap cleanup EXIT
git clone -q -c gc.auto=0 -c maintenance.auto=false --filter=blob:none --no-checkout "$repo" "$w/f"
git -C "$w/f" cat-file -e "$ref^{commit}" 2>/dev/null || { echo "FAIL: ref $ref is not in the factory repo" >&2; exit 1; }
git -C "$w/f" cat-file -e "$tag^{commit}" 2>/dev/null || { echo "FAIL: newTag $tag is not in the factory repo" >&2; exit 1; }
git -C "$w/f" merge-base --is-ancestor "$tag" "$ref" || { echo "FAIL: newTag ${tag:0:7} is not an ancestor of ref ${ref:0:7}: image newer than the config" >&2; exit 1; }
# paths: of the image workflow at the ref (inline list `paths: [a, b/**]`)
# (inline `paths: [a, b/**]` or a block list `paths:` + `- a`; the first `paths:` of the file, i.e. the push trigger)
wf="$(git -C "$w/f" show "$ref:.github/workflows/agent-image.yml")"
paths="$(sed -nE 's/^ *paths: *\[(.*)\].*/\1/p' <<<"$wf" | head -1 | tr ',' '\n' | sed -E 's/^ *//; s/ *$//')"
[ -n "$paths" ] || paths="$(awk '/^ *paths: *$/ {f=1; next} f && /^ *- / {sub(/^ *- */, ""); sub(/ *(#.*)?$/, ""); print; next} f {exit}' <<<"$wf")"
[ -n "$paths" ] || { echo "FAIL: cannot read paths: of agent-image.yml at ${ref:0:7}" >&2; exit 1; }
changed="$(git -C "$w/f" diff --name-only "$tag" "$ref")"
bad=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  while IFS= read -r p; do
    case "$p" in
      */\*\*) [[ "$f" == "${p%\*\*}"* ]] && bad+="$f"$'\n' ;;
      *) [ "$f" = "$p" ] && bad+="$f"$'\n' ;;
    esac
  done <<<"$paths"
done <<<"$changed"
if [ -n "$bad" ]; then
  echo "FAIL: newTag ${tag:0:7} is older than ref ${ref:0:7} and these files that build the agent image changed in between:" >&2
  printf '  %s' "$bad" >&2
  echo "Pin newTag to the commit that built the image for ref (the last commit touching them)." >&2
  exit 1
fi
# 3. the tag exists in the registry (2026-12-07, gitops#414: newTag was a commit that did not build an image, so
#    run-dispatcher was in ImagePullBackOff and every run stayed Pending). A config-only commit has no image.
manifest_url="${IMAGE_MANIFEST_URL:-https://ghcr.io/v2/majowka/factory-agent/manifests}"
token_url="${IMAGE_TOKEN_URL-https://ghcr.io/token?scope=repository:majowka/factory-agent:pull}"
token=""
[ -z "$token_url" ] || token="$(curl -fsS --retry 3 --max-time 20 "$token_url" | grep -oE '"token" *: *"[^"]+' | cut -d'"' -f4)"
code="$(curl -sS --retry 3 --max-time 20 -o /dev/null -w '%{http_code}' -I ${token:+-H "Authorization: Bearer $token"}   -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'   "$manifest_url/$tag" || true)"
case "$code" in
  200) ;;
  *) echo "FAIL: image ghcr.io/majowka/factory-agent:${tag:0:7} is not in the registry (HTTP $code). Pin newTag to a commit whose agent-image run succeeded." >&2; exit 1 ;;
esac
echo "ok: all refs ${ref:0:7}, newTag ${tag:0:7} is an ancestor and no image-building file changed since"
