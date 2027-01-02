# karpenter-proxmox (PoC)

Autoskalowanie workerów k3s przez Karpenter + provider Proxmox (`sergelogvinov/karpenter-provider-proxmox`,
chart 0.7.2, app v0.17.0). Testowy klaster PVE `KRA-PROXMOXC-03` (region `kra`), sieć EVPN/VXLAN `kamilpoc`
(VNI `100099`, `10.99.0.0/24`, MTU `1450`, DHCP `10.99.0.100-250` i masquerade na CHR `maj-kra01-rt01`).

## Założenia

- Kontroler działa tylko na węźle `kamil-karpenter-host` (`dedicated=karpenter:NoSchedule`): tylko ten węzeł widzi API PVE.
- Nowe węzły: Ubuntu noble, Tailscale (`tag:k3s-worker`) + k3s agent (`node-ip` z Tailscale, `flannel-iface=tailscale0`),
  `provider-id` ustawiony przez kubelet. Bez Proxmox CCM (mastery mają `disable-cloud-controller`).
- NodePool `kamil-poc`: limit 25 węzłów, 120 vCPU / 640 GiB (ok. połowa testowego PVE), bez taintu (pody Pending, których nie da się umieścić na obecnych workerach, wywołają scale-up, w granicach limitów), konsolidacja `WhenEmpty` po 5 min. Provisioner zbiera pody do batcha przez maks. 30 s (`batchMaxDuration`, idle 5 s), żeby wygładzić skokowe tworzenie VM.

## Sekrety (poza repo, tworzone ręcznie z Infisical `infra-platform/prod`)

| Secret (kube-system) | Klucze | Źródło |
|---|---|---|
| `karpenter-provider-proxmox` | `config.yaml` (`clusters: [{url, token_id, token_secret, region: kra, insecure: true}]`) | `/kra/kamil-karpenter` (`API_HOST`, `API_TOKEN_ID`, `API_TOKEN`) |
| `karpenter-template-values` | `K3sURL`, `K3sURLFallback`, `K3sToken` (agent-token), `K3sVersion`, `TsAuthKey` | master k3s, `/tailscale/AUTH_KEY` |

`K3sURL` wskazuje lokalnego mastera w KRA (`kamil-master-kra1`, tylko apiserver bez etcd, adres Tailscale z Endpointów),
żeby watch podów kontrolera NetworkPolicy każdego węzła nie szedł po WAN. Nowy węzeł zna przy starcie tylko ten jeden adres,
więc `join-k3s.sh` sprawdza `K3sURL/ping` i przy braku odpowiedzi używa `K3sURLFallback` (master poza KRA, np. sysc2).
Po dołączeniu agent sam dostaje listę masterów i przełącza się przy awarii, ale nie wraca na kra1 po jego powrocie
(restart `k3s-agent` na węzłach stałych).

Sekrety są ręczne, bo ESO/ExternalSecret nie jest jeszcze zainstalowany w klastrze; po jego wdrożeniu zastąpić je ExternalSecret.
Zmiany tylko przez PR. Test: pod z `nodeSelector: {pool: kamil-poc}` (wymusza węzeł z tej puli) ->
nowy NodeClaim -> VM na PVE -> węzeł Ready.

## Znane ryzyka PoC

- Dyski VM leżą na współdzielonym storage `KRA-QNAP-01_HDD` (QNAP po FC, LVM na LUN 2 TiB, wspólny dla 6 węzłów, 20 GB na VM). `local-lvm` na PVE jest wyłączony i nie jest używany. Storage ma ok. 1,9 TiB wolnego miejsca, ale tworzenie VM może zwalniać na blokadach współdzielonego storage. Limit 25 węzłów / 120 vCPU jest twardą granicą puli; przy równoległym provisioningu Karpenter może ją chwilowo przekroczyć, a zmiana limitu nie usuwa już istniejących VM.

- Instalatory Tailscale i k3s pobierane z internetu do pliku (sprawdzany shebang, bez `curl | sh`); k3s przypięty wersją, Tailscale bez pinu. Token k3s kasowany dopiero po udanej instalacji.

- Bez CCM: węzły są kojarzone z VM przez `provider-id` z kubeleta, nie przez CCM.
- `TsAuthKey` to współdzielony klucz (nie ephemeral): usunięte węzły zostają w tailnecie jako offline.
- `insecure: true` dla API PVE (certyfikat self-signed na teście).
