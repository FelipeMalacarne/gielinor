# Volumes em ZFS no saradomin

O [OpenEBS ZFS LocalPV](https://github.com/openebs/zfs-localpv) cria cada PVC como um dataset ZFS
filho do pool da classe, com cota, expansão online e snapshots. Ele substitui o `local-path`, que
só cria diretórios no disco do nó (FEL-159). Os pools são do host e saem do nix-config:
`docs/saradomin-zfs.md` lá.

| Classe | Pool pai | recordsize | Uso |
| -- | -- | -- | -- |
| `ssd` | `rpool/k8s` | 128k | A padrão a partir da fase 4: configs, Grafana, Prometheus, Loki, n8n, Home Assistant, RustFS |
| `ssd-db` | `rpool/k8s` | 16k | O Postgres do CNPG |
| `ssd-shared` | `rpool/k8s` | 128k | Qualquer volume que vários pods montam ao mesmo tempo: o cache do jogo do Chronicle e o `n8n-sandbox-api`, cujo chart só faz RollingUpdate |
| `hdd` | `media/k8s` | 1M | O `media-library`, no HD USB |

Todas usam `Retain`, `refquota`, `WaitForFirstConsumer` e expansão. Com `Retain`, apagar o PVC não
apaga o dataset: o PV fica `Released` e o dado continua no pool até alguém apagar o PV e o
`ZFSVolume` dele. A `hdd` e a `ssd-shared` têm `shared: "yes"`, porque vários pods montam o mesmo
volume.

O `rpool` só existe depois do reinstall da fase 3 do runbook. Até lá, um PVC na `ssd` ou na
`ssd-db` fica `Pending`.

## O userland do ZFS

A imagem `openebs/zfs-driver` não traz o `zfs`. O DaemonSet monta o `/` do host em `/host` e põe em
`/sbin/zfs` um wrapper (ConfigMap `openebs-zfspv-bin`) que faz `chroot /host` e roda `/sbin/zfs`,
`/usr/sbin/zfs` ou o `zfs.bin` dos values. O NixOS não tem os dois primeiros, então `zfs.bin` aponta
para `/run/current-system/sw/bin/zfs`. Assim o driver usa o mesmo userland do módulo do kernel do
host (2.4.4 hoje), sem risco de versão diferente. O `/dev/zfs` chega pelo `/dev` do host, montado
no container.

O driver só executa `zfs`, nunca `zpool`. Os datasets nascem com `mountpoint=legacy` e são montados
com `mount -t zfs` de dentro do container, no diretório do kubelet (`/var/lib/kubelet`, o do K3s).

## Snapshots

O snapshot-controller (`snapshot-controller.yaml`) traz os CRDs `snapshot.storage.k8s.io` na
versão dele, e a `VolumeSnapshotClass` `zfs` é a padrão. O chart do OpenEBS também traz um
snapshot-controller e CRDs, de uma versão anterior; os dois ficam desligados nos values.

```yaml
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata:
  name: <pvc>-<data>
spec:
  source:
    persistentVolumeClaimName: <pvc>
```

O snapshot vira um `zfs snapshot` do dataset. O sanoid do host também tira snapshots diários do
`rpool/k8s`, recursivos, fora do Kubernetes, e guarda sete.

## Cota e snapshots

A `refquota` de cada volume não conta os snapshots dele: um volume cheio de 20Gi continua
gravando mesmo com snapshots antigos. A `quota=300G` do `rpool/k8s`, que vem do nix-config, conta
tudo abaixo dele, inclusive os snapshots dos filhos. Quando o `rpool/k8s` enche, todos os volumes
da `ssd`, da `ssd-db` e da `ssd-shared` param de gravar juntos, mesmo abaixo da própria cota.

Os pedidos dos volumes no SSD somam cerca de 176Gi na fase 4. O Prometheus e o Loki ficam na
`ssd`, com snapshots, por simplicidade: um dataset só e uma cota só. Os sete snapshots diários
seguram o que os dois reescrevem, que pode chegar a dezenas de GB; a folga até os 300G é para
isso. A cota não reserva espaço, e sobe online quando apertar:

```sh
ssh saradomin zfs list -o name,used,usedbysnapshots,quota -r -d 1 rpool/k8s
ssh -t saradomin sudo zfs set quota=<novo> rpool/k8s
```

Ponha o mesmo valor no layout do nix-config (`hosts/saradomin/zfs-disk.nix`), senão um reinstall
volta à cota antiga.

## Conferir

```sh
kubectl --context=saradomin -n storage get pods
kubectl --context=saradomin get zfsnodes.zfs.openebs.io -n storage -o yaml
kubectl --context=saradomin get storageclass
```

O `ZFSNode` do saradomin lista os pools que o driver enxerga.
