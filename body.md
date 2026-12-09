Dodaje Radar (skyhook-io/radar, Apache-2.0) jako Application ArgoCD: read-only UI klastra (Issues, topologia, timeline zmian, widok Helm/ArgoCD, logi).

**Co wdraża**
- chart OCI `ghcr.io/skyhook-io/charts/radar` 1.23.1 (podpisany cosign), obraz `ghcr.io/skyhook-io/radar:1.23.1`, ns `radar`, 1 replika, 100m/256Mi (limit 1 CPU/1Gi)
- RBAC: sam odczyt (get/list/watch, CRD-y), `selfsubjectaccessreviews:create` do wykrywania uprawnień. Bez Secretów (`secretAccess: none`), bez exec, port-forward, zapisu Helm, self-upgrade. Zostają logi podów.
- MCP wyłączone (bez auth `/mcp` ma narzędzia zapisu), telemetria wyłączona
- Service tylko ClusterIP. **Bez wystawienia na zewnątrz**: `auth.mode=none` = każdy, kto dotrze do UI, widzi cały klaster (bez Secretów).

**Weryfikacja:** `helm template` z tymi wartościami renderuje się, w ClusterRole nie ma verbów zapisu ani `secrets`.

**Uwaga:** digest obrazu nie da się wpiąć przez chart (tag z `@sha256` wywala `semverCompare`), więc pin = wersja chartu + tag; digest indexu 1.23.1 w komentarzu.

**Po merge:** ArgoCD zsynchronizuje sam. Dostęp do czasu wystawienia: `kubectl port-forward -n radar svc/radar 9280:9280`.
