#!/usr/bin/env python3
"""Zone tool cache (cache-pack component toolcache): fetch the setup-python/-node/-go versions listed in want.json
from the official actions/{python,node}-versions manifests and go.dev, check each archive against the sha256 GitHub
(release asset digest) or go.dev publishes, install it the way the setup-* action would (Python: the release's setup.sh;
Node, Go: extract) under RUNNER_TOOL_CACHE, and publish one tar.gz per version plus index.txt under OUT for the
runners' init-toolcache. Runners only read: nothing a job does reaches this server.

index.txt: one line per version, "<Tool> <version> <sha256 of the tar.gz>"; tarball <Tool>/<version>/x64.tar.gz
holds the x64 directory exactly as RUNNER_TOOL_CACHE/<Tool>/<version>/x64.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request

TC = os.environ["RUNNER_TOOL_CACHE"]
OUT = os.environ.get("TOOLCACHE_OUT", "/srv/tools")
WANT = json.load(open(os.environ.get("TOOLCACHE_WANT", "/etc/toolcache/want.json")))
SOURCES = {  # want.json key: (actions repo, tool-cache directory name)
    "python": ("python-versions", "Python"),
    "node": ("node-versions", "node"),
    "go": ("go-versions", "go"),
}
GO_DL = "https://go.dev/dl/?mode=json&include=all"
PY_PLATFORM = os.environ.get("TOOLCACHE_PY_PLATFORM", "24.04")  # runner image: ubuntu 24.04


def get(url, path=None, timeout=600):
    req = urllib.request.Request(url, headers={"User-Agent": "toolcache", "Accept": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        if path is None:
            return r.read()
        with open(path, "wb") as f:
            shutil.copyfileobj(r, f, 1 << 20)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def resolve(key, spec, manifest):
    """Newest stable release matching spec ("3.13" -> 3.13.x), with its linux x64 file."""
    for rel in manifest:  # manifests list newest first
        v = rel["version"]
        if not rel.get("stable", True) or not (v == spec or v.startswith(spec + ".")):
            continue
        for f in rel["files"]:
            if f.get("platform") == "linux" and f.get("arch") == "x64" and (
                key != "python" or f.get("platform_version") == PY_PLATFORM
            ) and "freethreaded" not in f["filename"]:
                return v, f
    return None, None


def asset_digest(repo, f):
    tag = f["download_url"].split("/releases/download/", 1)[1].split("/", 1)[0]
    rel = json.loads(get(f"https://api.github.com/repos/actions/{repo}/releases/tags/{tag}", timeout=60))
    for a in rel["assets"]:
        if a["name"] == f["filename"] and (a.get("digest") or "").startswith("sha256:"):
            return a["digest"].split(":", 1)[1]
    raise RuntimeError(f"no sha256 digest for {f['filename']} in {repo} {tag}")


def resolve_go(spec, releases):
    """Go from go.dev (sha256 published there; older go-versions assets carry no GitHub digest). setup-go installs
    the same archive this way when it falls back to go.dev: the tree under go/ becomes the version directory."""
    for rel in releases:  # newest first
        v = rel["version"].removeprefix("go")
        if not rel.get("stable") or not (v == spec or v.startswith(spec + ".")):
            continue
        for f in rel["files"]:
            if f["os"] == "linux" and f["arch"] == "amd64" and f["kind"] == "archive":
                return v, {"filename": f["filename"], "download_url": "https://dl.google.com/go/" + f["filename"],
                           "sha256": f["sha256"]}
    return None, None


def install(key, tool, version, archive):
    dest_ver = os.path.join(TC, tool, version)
    shutil.rmtree(dest_ver, ignore_errors=True)
    if key == "python":
        with tempfile.TemporaryDirectory(dir=os.environ.get("TOOLCACHE_TMP")) as x:
            subprocess.run(["tar", "-xzf", archive, "-C", x], check=True)
            # as actions/setup-python (src/install-python.ts installPython): the interpreter finds libpython here
            env = dict(os.environ, RUNNER_TOOL_CACHE=TC, LD_LIBRARY_PATH=os.path.join(x, "lib"))
            env.pop("AGENT_TOOLSDIRECTORY", None)
            subprocess.run(["bash", "./setup.sh"], cwd=x, env=env, check=True, stdout=subprocess.DEVNULL)
    else:
        os.makedirs(os.path.join(dest_ver, "x64"))
        cmd = ["tar", "-xzf", archive, "-C", os.path.join(dest_ver, "x64")]
        if key == "go":
            cmd += ["--strip-components=1", "go"]
        subprocess.run(cmd, check=True)
        open(os.path.join(dest_ver, "x64.complete"), "w").close()
    if not os.path.exists(os.path.join(dest_ver, "x64.complete")):
        raise RuntimeError(f"{tool} {version}: install left no x64.complete")
    return dest_ver


def main():
    index = {}
    p = os.path.join(OUT, "index.txt")
    if os.path.exists(p):
        for line in open(p):
            t, v, s = line.split()
            index[(t, v)] = s
    keep, failed = {}, 0

    def keep_previous(tool, spec):
        # a spec that failed this round keeps the version it was served before (e.g. a new patch release whose
        # download failed), so runners do not lose it until the next successful round
        old = [k for k in index if k[0] == tool and (k[1] == spec or k[1].startswith(spec + "."))
               and os.path.exists(os.path.join(OUT, k[0], k[1], "x64.tar.gz"))]
        for k in old:
            keep[k] = index[k]
            print(f"toolcache: {tool} {spec}: keeping {k[1]} from the previous round", file=sys.stderr)
    for key, specs in WANT.items():
        repo, tool = SOURCES[key]
        try:
            url = GO_DL if key == "go" else f"https://raw.githubusercontent.com/actions/{repo}/main/versions-manifest.json"
            manifest = json.loads(get(url, timeout=60))
        except Exception as e:
            print(f"toolcache: {repo} manifest: {e}", file=sys.stderr)
            keep.update({k: s for k, s in index.items() if k[0] == tool})  # keep what we have
            failed += 1
            continue
        for spec in specs:
            version, f = resolve_go(spec, manifest) if key == "go" else resolve(key, spec, manifest)
            if not version:
                print(f"toolcache: {key} {spec}: no linux x64 release", file=sys.stderr)
                keep_previous(tool, spec)
                failed += 1
                continue
            tgz = os.path.join(OUT, tool, version, "x64.tar.gz")
            if (tool, version) in index and os.path.exists(tgz):
                keep[(tool, version)] = index[(tool, version)]
                continue
            try:
                want_sha = f.get("sha256") or asset_digest(repo, f)
                with tempfile.TemporaryDirectory(dir=os.environ.get("TOOLCACHE_TMP")) as d:
                    arch = os.path.join(d, f["filename"])
                    get(f["download_url"], arch)
                    got = sha256(arch)
                    if got != want_sha:
                        raise RuntimeError(f"sha256 {got} != published {want_sha}")
                    src = install(key, tool, version, arch)
                os.makedirs(os.path.dirname(tgz), exist_ok=True)
                subprocess.run(["tar", "-czf", tgz + ".tmp", "-C", src, "x64", "x64.complete"], check=True)
                os.replace(tgz + ".tmp", tgz)
                shutil.rmtree(src, ignore_errors=True)
                keep[(tool, version)] = sha256(tgz)
                print(f"toolcache: {tool} {version} ({spec}) ok, archive sha256 {want_sha}")
            except Exception as e:
                print(f"toolcache: {tool} {version} ({spec}): {e}", file=sys.stderr)
                keep_previous(tool, spec)
                failed += 1
    with open(p + ".tmp", "w") as fh:
        for (t, v), s in sorted(keep.items()):
            fh.write(f"{t} {v} {s}\n")
    os.replace(p + ".tmp", p)
    # versions no longer wanted (an older patch release, a spec removed from want.json)
    for t in os.listdir(OUT):
        if not os.path.isdir(os.path.join(OUT, t)):
            continue
        for v in os.listdir(os.path.join(OUT, t)):
            if (t, v) not in keep:
                shutil.rmtree(os.path.join(OUT, t, v), ignore_errors=True)
                print(f"toolcache: removed {t} {v}")
    print(f"toolcache: {len(keep)} versions published, {failed} failures")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
