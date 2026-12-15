# Saradomin em ZFS: o lado do cluster

Este roteiro complementa o runbook do host, `docs/saradomin-zfs.md` no nix-config (FEL-159). O
runbook cria os pools e reinstala o SSD. Este arquivo diz o que muda no cluster em cada fase:
quando cada PR do gielinor entra, como os apps param e como os dados chegam aos volumes novos.
A numeração das fases é a do runbook.

| PR | Entra | O que faz |
| -- | -- | -- |
| A: OpenEBS e classes | Fase 1, depois do passo 1.3 (pool `media` criado) | `infrastructure/storage`: OpenEBS ZFS LocalPV, as classes `ssd`, `ssd-db` e `hdd`, o snapshot-controller |
| B: `media-library` | Fase 1, passo 1.4 | O PVC `media-library` na `hdd`, os apps de mídia nele, o filebrowser no namespace `media` |
| C: PVCs nas classes novas | Fase 4, depois do reinstall | Todos os PVCs na `ssd` ou na `ssd-db`, e a `ssd` como padrão |

Cada merge na `main` é um deploy: o `saradomin-root` sincroniza sozinho. Faça cada merge só na
hora do passo dele, com o OK do Felipe.

## Pausar e retomar o Argo CD

Com o sync automático ligado, o self-heal desfaz um `kubectl scale` em segundos. Para parar apps,
pause o `saradomin-root`. Ele gerencia a si mesmo, então nada reverte a pausa:

```sh
kubectl --context=saradomin -n argocd patch application saradomin-root --type merge \
  -p '{"spec":{"syncPolicy":{"automated":null}}}'
kubectl --context=saradomin -n argocd get application saradomin-root \
  -o jsonpath='{.spec.syncPolicy.automated}{"\n"}'
```

Siga só se a segunda linha sair vazia. Para retomar, o que também aplica a `main` na hora:

```sh
kubectl --context=saradomin -n argocd patch application saradomin-root --type merge \
  -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
```

Se a pausa ficar esquecida, `make bootstrap-argocd CLUSTER=saradomin AGE_KEY_FILE=...` aplica o
`root-application.yaml` do checkout, com o sync automático (`docs/argocd.md`).

## Fase 1: OpenEBS e a mídia no `media-library`

### 1.3a Instalar o OpenEBS (PR A)

Depois do passo 1.3 do runbook, com o pool `media` `ONLINE`, faça o merge do PR A e confira:

```sh
kubectl --context=saradomin -n storage get pods
kubectl --context=saradomin -n storage get zfsnodes.zfs.openebs.io -o yaml | grep -A3 'pools:'
kubectl --context=saradomin get storageclass
```

Siga só se:

- os pods `zfs-localpv-controller`, `zfs-localpv-node` e `snapshot-controller` estão `Running`;
- o `ZFSNode` do saradomin lista o pool `media`;
- as classes `ssd`, `ssd-db` e `hdd` existem, e só o `local-path` é `(default)`.

Se o `zfs-localpv-node` reclama de `zfs` não encontrado, confira `ls -l /run/current-system/sw/bin/zfs`
no host: o caminho vem de `zfs.bin` em `infrastructure/storage/zfs-localpv.yaml`.

Para voltar, reverta o PR A. Nenhum volume usa as classes ainda.

### 1.4 Copiar o `/data` para o `media-library` (PR B)

O `/data` do host tem `downloads`, `media` e `switch`, cerca de 261 GB em 14/12, e o `rustfs`, que
fica onde está nesta fase e não é copiado (ver 2.4). Os arquivos de `media` são hardlinks dos de
`downloads`, então a cópia é uma passada só, com `-H`, enquanto nada escreve.

1. Pause o Argo CD ([acima](#pausar-e-retomar-o-argo-cd)).
2. Pare quem monta o `/data`:

   ```sh
   kubectl --context=saradomin -n media scale deploy \
     qbittorrent sonarr radarr bazarr jellyfin aerofoil --replicas=0
   kubectl --context=saradomin -n files scale deploy filebrowser --replicas=0
   kubectl --context=saradomin -n dashboard scale deploy glance --replicas=0
   kubectl --context=saradomin get pods -A |
     grep -E 'qbittorrent|sonarr|radarr|bazarr|jellyfin|aerofoil|filebrowser|glance'
   ```

   Siga só quando o `grep` não listar nada.
3. Do checkout do PR B, crie o PVC e rode a cópia:

   ```sh
   kubectl --context=saradomin -n media apply -f clusters/saradomin/apps/media/media-library.yaml
   kubectl --context=saradomin apply -f docs/saradomin-zfs-migration/media-library-copy.yaml
   kubectl --context=saradomin -n media wait --for=condition=complete --timeout=12h job/media-library-copy
   kubectl --context=saradomin -n media logs job/media-library-copy | tail -n 12
   ```

   O Job copia com `rsync -aHAX --numeric-ids`, roda uma segunda passada que não pode listar nada,
   compara o número de arquivos com mais de um link na origem e no destino e termina com
   `COPY-OK`. Se ele falhar, leia o log, apague o Job e rode de novo: o `rsync` continua de onde
   parou.
4. No host, confira o dataset (sem sudo):

   ```sh
   zfs list -r -o name,used,refquota,recordsize,mountpoint media/k8s
   ```

   O dataset `media/k8s/pvc-...` tem `refquota` de 3T, `recordsize` de 1M e o `used` perto do
   `du` do log.
5. Faça o merge do PR B e retome o Argo CD. O sync põe os apps de volta, agora no `media-library`;
   o filebrowser sobe no namespace `media`, e o namespace `files` sai (o `filebrowser-data` antigo
   vai junto: ele só tinha o índice e as preferências, e o admin vem do Secret).
6. Confira:

   ```sh
   kubectl --context=saradomin -n media get pods,pvc
   kubectl --context=saradomin -n media exec deploy/qbittorrent -- df -h /data
   kubectl --context=saradomin -n media exec deploy/sonarr -- \
     sh -c 'find /data/media -type f -links +1 | head -n 3 | xargs -r stat -c "%h %i %n"'
   kubectl --context=saradomin -n media delete job media-library-copy
   ```

   O `df` mostra o dataset do `media`, não o disco do sistema. Os arquivos da biblioteca têm 2 ou
   mais links. Abra o Jellyfin, o Sonarr e o filebrowser e veja a biblioteca.

O `/data` antigo continua no SSD como cópia de segurança até o reinstall da fase 3 apagar o SSD.
Depois que tudo estiver conferido, um PR no nix-config tira os diretórios de mídia do
`hosts/saradomin/storage.nix` (o runbook, passo 1.4).

**Voltar antes do merge do PR B:** retome o Argo CD; os apps voltam ao hostPath, intocado. Apague o
Job e o PVC. Com `Retain`, o dataset fica: apague o PV e depois o `ZFSVolume` de mesmo nome no
namespace `storage`, que destrói o dataset.

**Voltar depois do merge:** reverta o PR B. O que entrou depois do merge só existe no
`media-library`; copie de volta para o `/data` antes, com o mesmo Job e `/src` e `/dst` trocados.

## Fase 2: o que o cluster põe no staging

O runbook cria o `media/staging` em `/mnt/staging` e copia o estado do host, o home e o diretório
dos volumes do `local-path`. Antes dessas cópias, pare o cluster e tire o que ele precisa para a
fase 4. Rode no saradomin, de um shell com `set -o pipefail`.

### 2.1 Parar os apps

Pause o Argo CD. Ele fica pausado até o reinstall. Pausar o `saradomin-root` não pausa as
Applications filhas: `lastro`, `chronicle` e `mesa` têm sync automático próprio, e o self-heal delas
desfaria o scale. Pause as três também; com o root pausado, nada reverte o patch. Depois pare tudo
que escreve no Postgres ou num volume:

```sh
k() { sudo k3s kubectl "$@"; }
k -n argocd get application saradomin-root -o jsonpath='{.spec.syncPolicy.automated}{"\n"}'
for app in lastro chronicle mesa; do
  k -n argocd patch application "$app" --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'
done
k -n argocd get applications -o custom-columns=NAME:.metadata.name,AUTO:.spec.syncPolicy.automated
for ns in automation chronicle lastro security media n8n-sandbox dashboard object-storage; do
  k -n "$ns" scale deploy,statefulset --all --replicas=0
done
k -n databases scale deploy mesa --replicas=0
# O operador do Prometheus recria o StatefulSet; pare ele antes.
k -n observability scale deploy kube-prometheus-stack-operator --replicas=0
k -n observability scale deploy,statefulset --all --replicas=0
k get pods -A | grep -v -E 'kube-system|argocd|storage|databases|cert-manager|networking|tailscale'
# O grep acima pula o databases, onde a mesa roda: confira à parte.
k -n databases get pods
```

Siga só se a primeira linha sair vazia (o root pausado), todas as Applications mostrarem `<none>`
em `AUTO`, o grep listar só pods `Completed` ou nenhum e o `databases` não tiver pod `mesa-`. O
`postgres-main` continua no ar para o dump, com o operador do CNPG e o plugin.

Não há retomada nesta fase: o bootstrap da fase 4 recria o root e as filhas com o sync automático.
Para desistir antes do reinstall, devolva o `automated` às três e retome o root:

```sh
for app in lastro chronicle mesa; do
  k -n argocd patch application "$app" --type merge \
    -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
done
```

e depois o patch de retomada do root ([acima](#pausar-e-retomar-o-argo-cd)).

### 2.2 O dump do Postgres

O CNPG documenta o backup lógico com `pg_dump -Fc`, um banco por vez, e os roles com
`pg_dumpall -g` (CloudNativePG 1.30, `troubleshooting.md`, "Emergency backup"):

```sh
pg() { sudo k3s kubectl -n databases exec postgres-main-1 -c postgres -- "$@"; }
pgi() { sudo k3s kubectl -n databases exec -i postgres-main-1 -c postgres -- "$@"; }
sudo mkdir -p /mnt/staging/postgres
pg psql -At -c "select datname from pg_database where not datistemplate and datname <> 'postgres'"
for db in $(pg psql -At -c "select datname from pg_database where not datistemplate and datname <> 'postgres'"); do
  pg pg_dump -Fc -d "$db" | sudo tee "/mnt/staging/postgres/$db.dump" >/dev/null || echo "FALHOU $db"
done
pg pg_dumpall -g | sudo tee /mnt/staging/postgres/globals.sql >/dev/null
for f in /mnt/staging/postgres/*.dump; do
  sudo cat "$f" | pgi pg_restore -l >/dev/null && echo "ok $f"
done
```

Siga só se a lista tem `lastro`, `zitadel`, `mesa`, `chronicle` e `n8n` (e talvez `app`, o banco
inicial do CNPG), nenhum `FALHOU` apareceu e cada dump deu `ok`. O `globals.sql` é só referência:
os roles voltam pelo `managed.roles` do `Cluster`, com as senhas dos Secrets.

### 2.3 Os objetos que a fase 4 recria

O datastore do K3s não vai para o staging: o K3s da fase 4 começa vazio. Guarde o que a restauração
precisa saber dos volumes:

```sh
sudo mkdir -p /mnt/staging/k8s
k() { sudo k3s kubectl "$@"; }
k get pvc -A -o yaml | sudo tee /mnt/staging/k8s/pvcs.yaml >/dev/null
k get pv -o yaml | sudo tee /mnt/staging/k8s/pvs.yaml >/dev/null
k -n storage get zfsvolumes.zfs.openebs.io -o yaml | sudo tee /mnt/staging/k8s/zfsvolumes.yaml >/dev/null
sudo grep -c 'kind: PersistentVolumeClaim' /mnt/staging/k8s/pvcs.yaml
```

O `local-path` nunca limitou o tamanho; a `refquota` das classes novas limita ao tamanho pedido, e um
rsync da fase 4 que estoura a cota falha com o cluster fora do ar. Compare o uso de cada volume com o
pedido:

```sh
k get pv -o jsonpath='{range .items[*]}{.spec.local.path}{.spec.hostPath.path} {.spec.capacity.storage}{"\n"}{end}' |
  while read -r dir size; do
    [ -n "$dir" ] && echo "$(sudo du -sh "$dir" | cut -f1) de $size  ${dir##*/}"
  done
```

Os PVs do OpenEBS (o `media-library`) saem sem caminho e ficam de fora. Se um volume passa de uns
80 % do pedido, aumente o `storage` dele no PR C antes do merge: o `restore-pvcs.sh` usa o tamanho do
render. Se mesmo assim um Job da fase 4 estourar a cota, as classes têm expansão online: aumente o
PVC com `kubectl patch` e rode o Job de novo.

O `media-library` não precisa de cópia: o dataset dele já está no pool `media`, que o reinstall não
toca. O `zfsvolumes.yaml` e o `pvs.yaml` são o que liga o dataset ao PVC de novo na fase 4.

### 2.4 O RustFS

O `/data/rustfs` não vai para o staging. Nenhum app usa o RustFS ainda, então não há objeto a
guardar: o reinstall apaga o diretório, e na fase 4 o RustFS volta vazio num PVC próprio na `ssd`
(PR C).

Depois siga o runbook: o estado do host, o home e o `/var/lib/rancher/k3s/storage` em
`/mnt/staging/pvcs/`.
