#!/usr/bin/env bash
# Every image used by a step of a Tekton Task/Pipeline of the AI factory must be in the image-prepull DaemonSet
# (factory-agent-prepull), otherwise a node pulls it inside a run (mm#8307: 1 GB agent image, 5 min in `prepare`).
# Works on the rendered kustomization, so pins by tag and by digest (reviewer alias) are compared as they will be deployed.
# Pipelines with taskRef are not scanned: the referenced Tasks are scanned as Tasks of the same render.
# Usage: check-prepull-images.sh [dir]   (default apps/ai-factory/manifests; KUSTOMIZE_OUT=<file> uses a prebuilt render)
set -euo pipefail
dir="${1:-apps/ai-factory/manifests}"
tmp=()
cleanup() { [ "${#tmp[@]}" -eq 0 ] || rm -f "${tmp[@]}"; }
trap cleanup EXIT
out="${KUSTOMIZE_OUT:-}"
if [ -z "$out" ]; then out="$(mktemp)"; tmp+=("$out"); kustomize build "$dir" > "$out"; fi
tkdir="${TEKTON_DIR:-apps/tekton/manifests}"
tkout="${TEKTON_OUT:-}"
if [ -z "$tkout" ]; then
  [ -d "$tkdir" ] || { echo "Tekton manifests $tkdir not found (set TEKTON_DIR or TEKTON_OUT)" >&2; exit 1; }
  tkout="$(mktemp)"; tmp+=("$tkout"); kustomize build "$tkdir" > "$tkout"
fi
python3 - "$out" "$tkout" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
def steps(d):
    k = d.get("kind"); s = d.get("spec") or {}
    if k == "Task":
        yield from ((x, s) for x in (s.get("steps") or []) + (s.get("sidecars") or []))
    elif k == "Pipeline":
        for t in (s.get("tasks") or []) + (s.get("finally") or []):
            ts = t.get("taskSpec") or {}
            yield from ((x, ts) for x in (ts.get("steps") or []) + (ts.get("sidecars") or []))
needed = {}
for d in docs:
    for st, parent in steps(d):
        img = st.get("image") or (parent.get("stepTemplate") or {}).get("image")
        if not img:
            continue
        needed.setdefault(img, set()).add(f'{d["kind"]}/{d["metadata"]["name"]}')
prepull = set()
for d in docs:
    if d.get("kind") == "DaemonSet" and d["metadata"]["name"] == "factory-agent-prepull":
        ps = d["spec"]["template"]["spec"]
        prepull = {c["image"] for c in ps.get("containers", []) + ps.get("initContainers", [])}
if not prepull:
    sys.exit("DaemonSet factory-agent-prepull not found in the render")
# Tekton's own images (args of the controller in apps/tekton): entrypoint = init container of every step pod, shell = `prepare`/script steps.
tk = sys.argv[2] if len(sys.argv) > 2 else ""
if tk:
    found = set()
    for d in (x for x in yaml.safe_load_all(open(tk)) if x):
        if d.get("kind") == "Deployment" and d["metadata"]["name"] == "tekton-pipelines-controller":
            for c in d["spec"]["template"]["spec"]["containers"]:
                a = c.get("args", [])
                for flag in ("-entrypoint-image", "-shell-image"):
                    if flag in a:
                        found.add(flag)
                        needed.setdefault(a[a.index(flag) + 1], set()).add(f"tekton-pipelines-controller {flag}")
    for flag in ("-entrypoint-image", "-shell-image"):
        if flag not in found:
            sys.exit(f"::error::{flag} not found in the args of tekton-pipelines-controller (parser out of date?)")
missing = {i: u for i, u in needed.items() if i not in prepull}
for i in sorted(needed):
    print(("MISSING " if i in missing else "ok      ") + i + f"  ({len(needed[i])} users)")
if missing:
    for i, u in missing.items():
        print(f"::error::step image not in image-prepull.yaml: {i} (used by {', '.join(sorted(u))})")
    sys.exit(1)
PY
