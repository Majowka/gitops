#!/usr/bin/env python3
"""Render the per-location cache pack from cache-pack/zones.yaml and cache-pack/templates.

  python3 scripts/cache-pack.py           write the generated files
  python3 scripts/cache-pack.py --check   exit 1 if a generated file is missing or differs, or a rule is broken

Generated per zone: apps/registry-cache{,-gcr,-mcr}/manifests/zone-<z>.yaml (Docker Hub, mirror.gcr.io, MCR),
apps/registry-cache/manifests/zone-<z>-ghcr.yaml (ghcr.io proxy for containerd), zone-<z>-ghcr-blobs.yaml (ghcr.io
layer store for the runners' dockerd and buildkit), apps/apt-cache/manifests/zone-<z>.yaml (apt),
apps/registry-cache/manifests/zone-<z>-actions-cache.yaml (GitHub Actions cache), zone-<z>-ecr.yaml (public.ecr.aws), zone-<z>-quay.yaml and zone-<z>-rhel.yaml (quay.io and
registry.access.redhat.com, only zones that list their ClusterIP), zone-<z>-pypi.yaml (PyPI, proxpi),
zone-<z>-npm.yaml (npm, Verdaccio), zone-<z>-go.yaml (Go modules, Athens), zone-<z>-toolcache.yaml (setup-* tool cache) and its shared
toolcache-config.yaml. Also checks that the apt
watchdog and the Karpenter cloud-init know every zone.
"""
import ipaddress
import pathlib
import re
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
PACK = ROOT / "cache-pack"

COMPONENTS = {
    # name: (template, output path, size key)
    "hub": ("hub.yaml", "apps/registry-cache/manifests/zone-{z}.yaml", "hub"),
    "gcr": ("gcr.yaml", "apps/registry-cache-gcr/manifests/zone-{z}.yaml", "gcr"),
    "mcr": ("mcr.yaml", "apps/registry-cache-mcr/manifests/zone-{z}.yaml", "mcr"),
    "ecr": ("ecr.yaml", "apps/registry-cache/manifests/zone-{z}-ecr.yaml", "ecr"),
    "quay": ("quay.yaml", "apps/registry-cache/manifests/zone-{z}-quay.yaml", "quay"),
    "rhel": ("rhel.yaml", "apps/registry-cache/manifests/zone-{z}-rhel.yaml", "rhel"),
    "ghcr": ("ghcr.yaml", "apps/registry-cache/manifests/zone-{z}-ghcr.yaml", "ghcr"),
    "ghcr_blobs": ("ghcr-blobs.yaml", "apps/registry-cache/manifests/zone-{z}-ghcr-blobs.yaml", "ghcr_blobs"),
    "apt": ("apt.yaml", "apps/apt-cache/manifests/zone-{z}.yaml", "apt"),
    "actions_cache": ("actions-cache.yaml", "apps/registry-cache/manifests/zone-{z}-actions-cache.yaml", "actions_cache"),
    "pypi": ("pypi.yaml", "apps/registry-cache/manifests/zone-{z}-pypi.yaml", "pypi"),
    "npm": ("npm.yaml", "apps/registry-cache/manifests/zone-{z}-npm.yaml", "npm"),
    "go": ("go.yaml", "apps/registry-cache/manifests/zone-{z}-go.yaml", "go"),
    "toolcache": ("toolcache.yaml", "apps/registry-cache/manifests/zone-{z}-toolcache.yaml", "toolcache"),
}
# containerd-only mirrors, opt-in: a zone gets one by listing its ClusterIP in `ips`
OPTIONAL = ("quay", "rhel")
TOOLCACHE_CONFIG = "apps/registry-cache/manifests/toolcache-config.yaml"
TOOLCACHE_FILES = ("fetch.py", "want.json", "nginx.conf")
SERVICE_CIDR = ipaddress.ip_network("10.43.0.0/16")  # k3s default; a zone on another cluster sets `service_cidr`


def zone_out(z, spec, name, default_out):
    """Output path of one component. A zone on another cluster (AKS) sets `out_root`: all its manifests go to
    <out_root>/manifests/zone-<z>-<component>.yaml, a separate ArgoCD Application with its own destination."""
    root = spec.get("out_root")
    if not root:
        return default_out.format(z=z)
    return f"{root}/manifests/zone-{z}-{name.replace('_', '-')}.yaml"


def placement(z, spec):
    p = spec["placement"]
    if "nodepool" in p:
        return f"      nodeSelector:\n        karpenter.sh/nodepool: {p['nodepool']}\n"
    if "nodeSelector" in p:
        lines = ["      nodeSelector:"]
        for k, v in p["nodeSelector"].items():
            lines.append(f"        {k}: {v}")
        if "tolerations" in p:
            lines.append("      tolerations:")
            for t in p["tolerations"]:
                lines.append(f"        - key: {t['key']}")
                for field in ("operator", "value", "effect"):
                    if field in t:
                        lines.append(f"          {field}: {t[field]}")
        return "\n".join(lines) + "\n"
    return (
        "      affinity:\n"
        "        nodeAffinity:\n"
        "          requiredDuringSchedulingIgnoredDuringExecution:\n"
        "            nodeSelectorTerms:\n"
        "              - matchExpressions:\n"
        "                  - key: topology.kubernetes.io/zone\n"
        "                    operator: In\n"
        f"                    values: [\"{p['zone']}\"]\n"
        "                  - key: node-role.kubernetes.io/control-plane\n"
        "                    operator: DoesNotExist\n"
    )


def components(spec):
    names = list(COMPONENTS)
    if spec.get("legacy_hub_gcr_mcr"):
        names = [n for n in names if n not in ("hub", "gcr", "mcr")]
    return [n for n in names if n not in spec.get("skip", []) and (n not in OPTIONAL or n in spec["ips"])]


def size_caps(sizes, caps):
    """nginx max_size of the ghcr proxy and MAX_KB of the ghcr layer store, derived from their emptyDir limits.

    nginx does not count files still being downloaded (use_temp_path=off puts them in the cache volume) and trims only
    periodically, so keep at least 2 GiB (more than one large image) free, and no more than 80% of the limit.
    The layer store prunes only finished blobs, so uploads in flight need their own room: at least 3 GiB, which is what
    its nginx lets in at once (limit_conn 3 uploads, client_max_body_size 1g)."""
    gib = {k: int(v[:-2]) for k, v in sizes.items() if k in ("ghcr", "ghcr_blobs") and re.fullmatch(r"\d+Gi", v)}
    if len(gib) != 2 or gib["ghcr"] < 4 or gib["ghcr_blobs"] < 4:
        return "ghcr and ghcr_blobs need a size of at least 4Gi, in whole Gi"
    mib = min(gib["ghcr"] * 1024 * 4 // 5, (gib["ghcr"] - 2) * 1024)
    caps["CACHE_MAX_GHCR"] = f"{mib // 1024}g" if mib % 1024 == 0 else f"{mib}m"
    caps["MAX_KB_GHCR_BLOBS"] = str(min(gib["ghcr_blobs"] * 2 // 3, gib["ghcr_blobs"] - 3) * 1024 * 1024)
    return ""


def render():
    cfg = yaml.safe_load((PACK / "zones.yaml").read_text(encoding="utf-8"))
    errors, files, seen_ips = [], {}, {}
    for z, spec in cfg["zones"].items():
        sizes = {**cfg["defaults"]["sizes"], **spec.get("sizes", {})}
        try:
            cidr = ipaddress.ip_network(spec.get("service_cidr", str(SERVICE_CIDR)))
        except ValueError as e:
            errors.append(f"{z}: service_cidr: {e}")
            continue
        mirrors = ["hub", "gcr", "mcr", "ghcr", "ecr"] + [k for k in OPTIONAL if k in spec["ips"]]
        for k in mirrors:
            ip = spec["ips"][k]
            if ipaddress.ip_address(ip) not in cidr:
                errors.append(f"{z}: {k} ClusterIP {ip} outside {cidr}")
            if ip in seen_ips:
                errors.append(f"{z}: {k} ClusterIP {ip} already used by {seen_ips[ip]}")
            seen_ips[ip] = f"{z}/{k}"
        if spec.get("out_root") and "ghcr" in components(spec):
            # another cluster: the k3s defaults (resolver 10.43.0.10, pod CIDR 10.42.0.0/16) would render silently wrong
            for key in ("dns_ip", "pod_cidr"):
                if key not in spec:
                    errors.append(f"{z}: zone with out_root and a ghcr proxy must set {key}")
        if "dns_ip" in spec:
            try:
                if ipaddress.ip_address(spec["dns_ip"]) not in cidr:
                    errors.append(f"{z}: dns_ip {spec['dns_ip']} outside {cidr}")
            except ValueError as e:
                errors.append(f"{z}: dns_ip: {e}")
        # Self-pruning caches must stop below their emptyDir limit, or kubelet evicts the pod and the cache with it.
        caps = {}
        if (errs := size_caps(sizes, caps)):
            errors.append(f"{z}: {errs}")
            continue
        for name in components(spec):
            tpl, out, size_key = COMPONENTS[name]
            t = (PACK / "templates" / tpl).read_text(encoding="utf-8")
            t = t.replace("@PLACEMENT@\n", placement(z, spec))
            for k in mirrors:
                t = t.replace(f"@IP_{k.upper()}@", spec["ips"][k])
            for k, v in sizes.items():
                t = t.replace(f"@SIZE_{k.upper()}@", v)
                # byte budget for servers that need a number: 80% of the emptyDir limit
                if v.endswith("Gi"):
                    t = t.replace(f"@BYTES_{k.upper()}@", str(int(float(v[:-2]) * 0.8 * 2**30)))
            for k, v in caps.items():
                t = t.replace(f"@{k}@", v)
            # cluster DNS and pod CIDR: k3s values unless the zone (another cluster) sets them
            t = t.replace("@DNS_IP@", spec.get("dns_ip", "10.43.0.10")).replace("@POD_CIDR@", spec.get("pod_cidr", "10.42.0.0/16"))
            t = t.replace("@ZONE@", z).replace("@TITLE@", spec["title"])
            left = sorted(set(re.findall(r"@[A-Z_]+@", t)))
            if left:
                errors.append(f"{zone_out(z, spec, name, out)}: unresolved placeholders {left}")
            files[zone_out(z, spec, name, out)] = t
        if spec.get("out_root") and "toolcache" in components(spec):
            files[f"{spec['out_root']}/manifests/toolcache-config.yaml"] = toolcache_config()
    files[TOOLCACHE_CONFIG] = toolcache_config()
    return cfg, files, errors


def toolcache_config():
    """One ConfigMap for every zone's toolcache: the fetcher, the version list, nginx."""
    out = [
        "---",
        "# GENERATED by scripts/cache-pack.py from cache-pack/toolcache. Do not edit by hand.",
        "apiVersion: v1",
        "kind: ConfigMap",
        "metadata:",
        "  name: toolcache-config",
        "  namespace: arc-runners",
        "data:",
    ]
    for name in TOOLCACHE_FILES:
        out.append(f"  {name}: |")
        for line in (PACK / "toolcache" / name).read_text(encoding="utf-8").splitlines():
            out.append(f"    {line}" if line else "")
    return "\n".join(out) + "\n"


def cross_checks(cfg):
    errors = []
    watchdog = (ROOT / "apps/apt-cache/manifests/watchdog.yaml").read_text(encoding="utf-8")
    cloud_init = (ROOT / "apps/karpenter-proxmox/manifests/cloud-init-template.yaml").read_text(encoding="utf-8")
    runners = (ROOT / "apps/arc-runner-set-org/values.yaml").read_text(encoding="utf-8")
    for z, spec in cfg["zones"].items():
        if spec.get("out_root"):
            continue  # other cluster: the k3s apt watchdog and Karpenter cloud-init do not apply
        if "apt" in components(spec) or z in ("ldc", "sysclay"):
            if f'ZONES="' not in watchdog or z not in watchdog.split('ZONES="', 1)[1].split('"', 1)[0].split():
                errors.append(f"apt watchdog: zone {z} missing from ZONES")
        if spec.get("karpenter") or "nodepool" in spec["placement"]:
            for k in ["hub", "gcr", "mcr", "ghcr", "ecr"] + [k for k in OPTIONAL if k in spec["ips"]]:
                if f'"http://{spec["ips"][k]}:5000"' not in cloud_init:
                    errors.append(f"karpenter cloud-init registries.yaml: {z} {k} mirror {spec['ips'][k]} missing")
    if '[registry."ghcr.io"]' not in runners:
        errors.append("arc-runner-set-org: buildkit has no ghcr.io mirror (zone layer store)")
    if '[registry."public.ecr.aws"]' not in runners or "certs.d/public.ecr.aws" not in runners:
        errors.append("arc-runner-set-org: public.ecr.aws not mirrored to registry-cache-ecr-${ZONE} (buildkit, dind)")
    if 'registry-cache-ghcr-${ZONE}-blobs' not in runners:
        errors.append("arc-runner-set-org: ghcr blob store is not chosen by ${ZONE}")
    if "ACTIONS_RUNNER_HOOK_JOB_STARTED" not in runners or 'pypi-cache-${ZONE}' not in runners \
            or 'npm-cache-${ZONE}' not in runners:
        errors.append("arc-runner-set-org: job-started hook for the zone's PyPI/npm caches missing")
    return errors


def main():
    check = "--check" in sys.argv[1:]
    cfg, files, errors = render()
    errors += cross_checks(cfg)
    for path, content in sorted(files.items()):
        p = ROOT / path
        current = p.read_text(encoding="utf-8") if p.exists() else None
        if current == content:
            continue
        if check:
            errors.append(f"{path}: {'missing' if current is None else 'differs from the template'}")
        else:
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8", newline="\n")
            print(f"written {path}")
    for e in errors:
        print(f"ERROR {e}", file=sys.stderr)
    if not errors and check:
        print(f"cache pack OK: {len(cfg['zones'])} zones, {len(files)} files")
    sys.exit(1 if errors else 0)


if __name__ == "__main__":
    main()
