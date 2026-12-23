# Cache pack: local caches in every location

Rule: wherever a k3s node or an ARC runner runs, images and packages come from a cache in the same location. Never
across the VPN to another DC. When the local cache does not answer, the client goes straight to the internet
(fail-open), never to another DC's cache.

## What a location gets

| Component | Upstream | Used by | File |
|---|---|---|---|
| hub | registry-1.docker.io | runner dockerd/buildkit (registry-mirrors), node containerd | `apps/registry-cache/manifests/zone-<z>.yaml` |
| gcr | mirror.gcr.io | runner dockerd (certs.d hosts.toml z fallbackiem, `GCR_CACHE_OFF_ZONES`), buildkit, node containerd | `apps/registry-cache-gcr/manifests/zone-<z>.yaml` |
| mcr | mcr.microsoft.com | runner dockerd (/etc/hosts), buildkit, node containerd | `apps/registry-cache-mcr/manifests/zone-<z>.yaml` |
| ghcr | ghcr.io (no credentials, token of the client) | node containerd | `apps/registry-cache/manifests/zone-<z>-ghcr.yaml` |
| ghcr_blobs | ghcr.io layers, filled by the runners | runner dockerd (`certs.d/ghcr.io/hosts.toml`, pull only) and buildkit (`buildkitd.toml` mirror) | `apps/registry-cache/manifests/zone-<z>-ghcr-blobs.yaml` |
| apt | Ubuntu/Debian mirrors | runner pods (/etc/hosts), CoreDNS rewrite | `apps/apt-cache/manifests/zone-<z>.yaml` |
| actions_cache | GitHub Actions cache (actions/cache, setup-* `cache:`) | patched runner (Majowka/arc-runner `run-with-cache.sh`), only while `/health` answers | `apps/registry-cache/manifests/zone-<z>-actions-cache.yaml` |
| pypi | pypi.org, files.pythonhosted.org (proxpi) | pip and uv in jobs on the host and in `container:` (PIP_INDEX_URL, UV_DEFAULT_INDEX from the runner's job-started hook via GITHUB_ENV, only while `/health` answers) | `apps/registry-cache/manifests/zone-<z>-pypi.yaml` |
| npm | registry.npmjs.org (Verdaccio, read-only) | npm/pnpm in jobs on the host and in `container:` (NPM_CONFIG_REGISTRY, same hook, only while `/-/ping` answers) | `apps/registry-cache/manifests/zone-<z>-npm.yaml` |
| go | proxy.golang.org (Athens, disk storage) | `go` in jobs on the host and in `container:` (GOPROXY with `\|` fallbacks, same hook, only while `/healthz` answers) | `apps/registry-cache/manifests/zone-<z>-go.yaml` |
| toolcache | actions/python-versions, node-versions, go.dev (versions in `cache-pack/toolcache/want.json`, sha256 checked) | runner init `init-toolcache` unpacks what the node's tool cache lacks (read only) | `apps/registry-cache/manifests/zone-<z>-toolcache.yaml` |

Plus, outside this repository: node mirrors in ans_inventory `group_vars/all/cache_pack.yml` (same ClusterIPs) and
the zone label from the zone-labeler (ans_playbooks `roles/arc_setup/tasks/registry_cache_topology.yml`).

## Adding a location (or one not covered yet)

1. `cache-pack/zones.yaml`: add the zone (title, placement, four free ClusterIPs from 10.43.92.0/24, sizes).
2. `python3 scripts/cache-pack.py` writes the manifests; `python3 scripts/cache-pack.py --check` must pass. It also
   checks that the apt watchdog (`apps/apt-cache/manifests/watchdog.yaml`, `ZONES`) and, for a Karpenter pool, the
   cloud-init `registries.yaml` (`apps/karpenter-proxmox`) know the zone.
3. zone-labeler: the nodes' subnet must map to the zone (otherwise the nodes get no zone and no caches).
4. ans_inventory: the same IPs in `group_vars/all/cache_pack.yml`, and in the group_vars of the location's node
   groups `cache_pack_zone: <z>` with `k3s_containerd_registries: "{{ cache_pack_registries }}"`. Deploy with
   Semaphore "bootstrap", tag `containerd_mirrors`, one node at a time (it restarts k3s).
5. Zabbix: a host per cache with the template "Docker Registry Cache by HTTP" ({$REGISTRY_URL} = `<svc>:5001`).
6. Proof: on a node `crictl pull` of a ghcr and a Docker Hub image shows up in the cache logs; the counters
   `registry_proxy_{hits,misses,pulled_bytes,pushed_bytes}_total` (pulled = from the internet, pushed = served) and
   the ghcr proxy `metrics.json` show the share served from the cache once it is warm.

## Known exceptions

- Sysclay Docker Hub, gcr and MCR are the older base Deployments (`registry-cache*.yaml`, `legacy_hub_gcr_mcr`);
  its apt file still carries the `apt-cache-vrtx` alias.
<<<<<<< HEAD
- PyPI/npm/Go: the `builder-org-fast` runners (no init container) do not get the hook yet. A job that sets its own
  PIP_INDEX_URL / NPM_CONFIG_REGISTRY / GOPROXY in `env:` keeps it; GOPRIVATE/GONOPROXY keep private modules off the proxy.
- Not cached yet: quay.io, registry.k8s.io, registry.access.redhat.com, cgr.dev, public.ecr.aws,
  GitHub release downloads other than the setup-* tool versions in `toolcache/want.json`.
=======
- PyPI/npm: the `builder-org-fast` runners (no init container) do not get the hook yet. A job that sets its own
  PIP_INDEX_URL / NPM_CONFIG_REGISTRY in `env:` keeps it.
- Not cached yet: quay.io, registry.k8s.io, registry.access.redhat.com, cgr.dev, public.ecr.aws, GitHub release downloads other than the setup-* tool versions in `toolcache/want.json`.
>>>>>>> feature/go-module-cache
