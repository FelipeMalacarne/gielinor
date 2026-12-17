# Saradomin em ZFS: o lado do cluster

Este roteiro complementa o runbook do host, `docs/saradomin-zfs.md` no nix-config (FEL-159). O
runbook cria os pools e reinstala o SSD. Este arquivo diz o que muda no cluster em cada fase:
quando cada PR do gielinor entra, como os apps param e como os dados chegam aos volumes novos.
A numeração das fases é a do runbook.

| PR | Entra | O que faz |
| -- | -- | -- |
| A: OpenEBS e classes | Fase 1, depois do passo 1.3 (pool `media` criado) | `infrastructure/storage`: OpenEBS ZFS LocalPV, as classes `ssd`, `ssd-db` e `hdd`, o snapshot-controller |
| B: `media-library` | Fase 1, passo 1.4 | O PVC `media-library` na `hdd`, os apps de mídia nele, o filebrowser no namespace `media` |
| C: PVCs nas classes novas | Fase 4, depois do reinstall | Todos os PVCs na `ssd`, na `ssd-db` ou na `ssd-shared`, a `ssd` como padrão, o RustFS num PVC e o WAL do Postgres numa pasta nova |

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
sudo chmod 0644 /mnt/staging/k8s/*.yaml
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
80 % do pedido, aumente o tamanho dele no PR C antes do merge: no próprio PVC ou, no Grafana, no
Prometheus, no Loki e no `n8n-sandbox-api`, nos values do chart (`observability/helmchart.yaml`,
`observability/loki.yaml`, `apps/n8n-sandbox/values.yaml`). O `restore-pvcs.sh` lê os dois do render.
Se mesmo assim um Job da fase 4 estourar a cota, as classes têm expansão online: aumente o
PVC com `kubectl patch` e rode o Job de novo.

O `media-library` não precisa de cópia: o dataset dele já está no pool `media`, que o reinstall não
toca. O `zfsvolumes.yaml` e o `pvs.yaml` são o que liga o dataset ao PVC de novo na fase 4.

### 2.4 O RustFS

O `/data/rustfs` não vai para o staging. Nenhum app usa o RustFS ainda, então não há objeto a
guardar: o reinstall apaga o diretório, e na fase 4 o RustFS volta vazio num PVC próprio na `ssd`
(PR C).

Depois siga o runbook: o estado do host, o home e o `/var/lib/rancher/k3s/storage` em
`/mnt/staging/pvcs/`.

## Fase 4: o cluster de volta, nos volumes novos (PR C)

Este é o passo 4.3 do runbook, depois de 4.1 e 4.2. O K3s volta com a CA e o token de antes e um
datastore vazio: não sobra nenhum objeto antigo para apagar, nem o Argo CD. Então nada precisa ser
apagado. A ordem é encher os volumes antes de os apps existirem:

1. o OpenEBS e as classes;
2. o `media-library` religado ao dataset que já está no pool `media`;
3. os outros PVCs criados nas classes novas e enchidos do staging, um Job de rsync por PVC;
4. o Postgres, criado vazio e restaurado do dump;
5. o bootstrap do Argo CD, que aplica o resto e encontra os volumes cheios.

O `storageClassName` de um PVC não muda depois de criado. Por isso cada PVC nasce já na classe
nova, criado do staging antes do Argo CD. O Argo CD e o Helm adotam o PVC que encontram com o mesmo
nome.

### 4.3.0 Preparar

Faça o merge do PR C. Com o cluster vazio, a `main` não chega a lugar nenhum até o bootstrap. Rode o
resto de um checkout atualizado da `main`, numa máquina com o contexto `saradomin`, o `kustomize`
com o KSOPS e a chave age:

```sh
export SOPS_AGE_KEY_FILE=<a chave age>
kc() { kubectl --context=saradomin "$@"; }
render() { kustomize build --enable-alpha-plugins --enable-exec "clusters/saradomin/$1"; }
work=$(mktemp -d)
# Sem sudo: o ssh não tem terminal para a senha. A fase 2 grava esses arquivos legíveis (0644).
for f in pvcs pvs zfsvolumes; do ssh saradomin cat "/mnt/staging/k8s/$f.yaml" > "$work/$f.yaml"; done
for f in pvcs pvs zfsvolumes; do test -s "$work/$f.yaml" || echo "VAZIO $f"; done
render "" > "$work/render.yaml"
yq 'select(.kind == "Namespace")' "$work/render.yaml" | kc apply -f -
```

Siga só se nenhum `VAZIO` apareceu.

### 4.3.1 O OpenEBS

```sh
render infrastructure/storage | kc apply -f -
kc wait --for=create --timeout=10m crd/zfsvolumes.zfs.openebs.io
kc wait --for=create --timeout=10m crd/volumesnapshotclasses.snapshot.storage.k8s.io
render infrastructure/storage | kc apply -f -
kc -n storage wait --for=create --timeout=10m daemonset/zfs-localpv-node
kc -n storage rollout status daemonset/zfs-localpv-node --timeout=10m
kc -n storage get zfsnodes.zfs.openebs.io -o yaml | grep -A8 'pools:'
kc get storageclass
ssh saradomin zfs list -o name,quota rpool/k8s media/k8s
```

O primeiro `apply` falha na `VolumeSnapshotClass`, porque o CRD ainda não existe; o segundo passa.
Cada `wait --for=create` leva um recurso só: com dois ou mais, o kubectl devolve `NotFound` na hora
em vez de esperar.
Siga só se o `ZFSNode` lista `rpool` e `media`, a `ssd` é `(default)` e o `zfs list` mostra o
`rpool/k8s` com `quota` de 300G e o `media/k8s`. O `local-path` também
aparece como padrão enquanto o K3s rodar o local-storage; os PVCs do repositório dizem a classe, e
o `--disable=local-storage` fica para um PR no nix-config.

### 4.3.2 Religar o `media-library`

O dataset do `media-library` passou pelo reinstall no pool `media`, mas o PV e o `ZFSVolume` dele
ficaram no datastore antigo. Recrie os dois a partir do staging, sem os campos do cluster antigo. O
`ZFSVolume` não tem subrecurso de status, então o `state: Ready` volta junto, e o driver não cria
nada (o procedimento de importação do OpenEBS, `docs/import-existing-volume.md` no zfs-localpv):

```sh
pv=$(yq -r '.items[] | select(.metadata.namespace == "media" and .metadata.name == "media-library") | .spec.volumeName' "$work/pvcs.yaml")
ssh saradomin zfs list -o name,used,refquota "media/k8s/$pv"
PV=$pv yq '.items[] | select(.metadata.name == env(PV))
  | del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields)' \
  "$work/zfsvolumes.yaml" | kc apply -f -
PV=$pv yq '.items[] | select(.metadata.name == env(PV))
  | del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields,
        .spec.claimRef.uid, .spec.claimRef.resourceVersion, .status)' \
  "$work/pvs.yaml" | kc apply -f -
yq 'select(.kind == "PersistentVolumeClaim" and .metadata.name == "media-library")' "$work/render.yaml" | kc apply -f -
kc -n storage get zfsvolumes.zfs.openebs.io "$pv"
kc -n media get pvc media-library
```

Siga só se o `zfs list` mostra o dataset com o `used` da fase 1, o `ZFSVolume` está `Ready` e o PVC
está `Bound` ao PV `$pv`. Se o PVC ficar `Pending` com outro volume sendo criado, apague o PVC antes
de qualquer pod montar: o dataset novo fica vazio e o antigo continua intacto.

### 4.3.3 Os outros volumes

`restore-pvcs.sh` gera, para cada PVC guardado na fase 2, o PVC novo e um Job que copia o
diretório do `local-path` em `/mnt/staging/pvcs/storage` para ele. A classe e o tamanho vêm do render do PR C:
do próprio PVC ou, no Grafana, no Prometheus, no Loki e no `n8n-sandbox-api`, que não estão no
render como PVC, dos values do chart. Ficam de fora o Postgres, que volta do dump, e o
`media-library`.

```sh
docs/saradomin-zfs-migration/restore-pvcs.sh "$work/pvcs.yaml" "$work/pvs.yaml" "$work/render.yaml" > "$work/restore.yaml"
yq -r 'select(.kind == "PersistentVolumeClaim") | .metadata.namespace + "/" + .metadata.name + " " + .spec.storageClassName' "$work/restore.yaml"
kc apply -f "$work/restore.yaml"
kc wait --for=condition=complete --timeout=2h job -A -l gielinor.felipe/restore=fel-159
kc get jobs -A -l gielinor.felipe/restore=fel-159
kc get pvc -A
```

Siga só se todos os Jobs estão `Complete` e todos os PVCs `Bound`. Um Job que falha deixa o motivo no
log (`kc -n <ns> logs job/<nome>`); apague o Job e aplique de novo, o `rsync` continua de onde parou.

Os casos à parte:

- **StatefulSets:** o PVC do Prometheus
  (`prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0`) e o
  do Loki (`storage-loki-0`) saem com o nome que o `volumeClaimTemplate` dá ao pod 0. O StatefulSet
  usa o PVC que já existe com esse nome em vez de criar outro. Sem esses dois, o Prometheus e o Loki
  começam vazios, o que só perde o histórico. Os dois ficam na `ssd`, com snapshots, por
  simplicidade. A `quota=300G` do `rpool/k8s` conta os snapshots, inclusive o que os dois
  reescrevem; se ela apertar, sobe online com `zfs set quota` (`infrastructure/storage/README.md`).
- **Charts:** o PVC do Grafana e o `n8n-sandbox-api` levam os rótulos e as anotações
  `meta.helm.sh/*` do staging, e o Helm adota o PVC em vez de recusar. O `n8n-sandbox-api` vai para
  a `ssd-shared`: o chart não deixa trocar o RollingUpdate da API, e na `ssd` o pod novo de cada
  rollout ficaria preso esperando a montagem do velho. O Grafana fica na `ssd`, com `Recreate`.
- **filebrowser:** o PVC está no namespace `media` desde o PR B.

### 4.3.4 O Postgres

O `Cluster` sobe vazio, pelo `initdb`, com os roles do `managed.roles` e os bancos dos `Database`.
Ele arquiva o WAL em `postgres-main-v2/`, não na pasta do cluster antigo (`backup/cluster-plugin.yaml`).
O plugin precisa do cert-manager:

```sh
render infrastructure/cert-manager | kc apply -f -
render infrastructure/cnpg | kc apply -f -
kc wait --for=create --timeout=10m crd/clusters.postgresql.cnpg.io
kc wait --for=create --timeout=10m crd/objectstores.barmancloud.cnpg.io
kc wait --for=create --timeout=10m crd/certificates.cert-manager.io
render infrastructure/cert-manager | kc apply -f -
kc -n databases wait --for=create --timeout=10m deploy/cloudnative-pg
kc -n databases wait --for=create --timeout=10m deploy/plugin-barman-cloud
kc -n databases rollout status deploy/cloudnative-pg --timeout=10m
kc -n databases rollout status deploy/plugin-barman-cloud --timeout=10m
# O mesa-db-secret, do role mesa, vem de apps/mesa, não de apps/postgres: sem ele o CNPG não
# cria o role, e o banco mesa não fica APPLIED.
yq 'select(.kind == "Secret" and .metadata.namespace == "databases")' "$work/render.yaml" | kc apply -f -
render apps/postgres | kc apply -f -
kc -n databases wait --for=condition=Ready --timeout=15m cluster/postgres-main
kc -n databases get pvc,databases.postgresql.cnpg.io
```

Siga só se o PVC `postgres-main-1` está na `ssd-db` e os cinco `Database` estão `APPLIED`. Então
restaure os dumps, como o CNPG documenta (1.30, `troubleshooting.md`, "Emergency backup"): um banco
por vez, sem dono, com o role do app. Cada banco tem o dono de mesmo nome. No saradomin:

```sh
pg() { sudo k3s kubectl -n databases exec postgres-main-1 -c postgres -- "$@"; }
pgi() { sudo k3s kubectl -n databases exec -i postgres-main-1 -c postgres -- "$@"; }
for db in lastro zitadel mesa chronicle n8n; do
  sudo cat "/mnt/staging/postgres/$db.dump" | pgi pg_restore --no-owner --role="$db" -d "$db" --verbose 2>&1 | tail -n 2
  echo "$db: $(sudo cat "/mnt/staging/postgres/$db.dump" | pgi pg_restore -l | awk '$4 == "TABLE" && $5 != "DATA"' | wc -l) no dump, $(pg psql -At -d "$db" -c "select count(*) from pg_tables where schemaname not in ('pg_catalog', 'information_schema')") no banco"
done
```

Siga só se nenhum `pg_restore` terminou com `errors ignored on restore` e as duas contagens de cada
banco batem. Se a fase 2 listou o banco `app` com tabelas, restaure-o igual, com `--role=app`.

### 4.3.5 O RustFS

Nada a fazer: o RustFS volta vazio, sem staging (ver 2.4). O PVC `rustfs-data`, na `ssd` com 50Gi,
não está no `pvcs.yaml` da fase 2, então o `restore-pvcs.sh` não o gera; o bootstrap o cria vazio
e o init container dá o volume ao usuário do RustFS.

### 4.3.6 O bootstrap

```sh
make bootstrap-argocd CLUSTER=saradomin AGE_KEY_FILE="$SOPS_AGE_KEY_FILE"
```

O alvo aplica o render inteiro e depois o `saradomin-root`. No cluster novo, o `apply` lista erros
`no matches for kind` para os tipos cujos CRDs os HelmCharts (Argo CD, Traefik, Tailscale,
kube-prometheus-stack) ainda instalam. O alvo segue mesmo assim, e o `saradomin-root` aplica o que
faltou quando os CRDs existirem. Se o `saradomin-root` não ficar `Synced`, rode o mesmo comando de
novo; ele é idempotente.

Por último, o alvo roda o `make cert-manager-issuers`: os `ClusterIssuer` e o Certificate
`saradomin-wildcard` de `infrastructure/cert-manager/issuers` ficam fora do Argo CD, e sem eles o
Traefik serve o `TRAEFIK DEFAULT CERT`. O certificado leva uns 3 minutos para ficar `Ready`.

Confira:

```sh
kc -n argocd get application saradomin-root
kc -n networking wait --for=condition=Ready --timeout=10m certificate/saradomin-wildcard
openssl s_client -connect grafana.saradomin.ftm.dev.br:443 -servername grafana.saradomin.ftm.dev.br </dev/null 2>/dev/null |
  openssl x509 -noout -issuer
kc get pvc -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,CLASS:.spec.storageClassName,STATUS:.status.phase
kc get pods -A | grep -v -E 'Running|Completed'
ssh saradomin zfs list -r -o name,used,refquota,recordsize rpool/k8s media/k8s
kc delete job -A -l gielinor.felipe/restore=fel-159
```

Siga só se o `saradomin-root` fica `Synced` e `Healthy`, o `saradomin-wildcard` fica `Ready`, o
`issuer` é o Let's Encrypt (`O=Let's Encrypt`), todo PVC está `Bound` numa das classes novas e
nenhum pod está preso. Abra o Grafana (o histórico do Prometheus), o Home Assistant, o n8n
(os workflows), o login do Zitadel, o lastro, o Jellyfin e o filebrowser. Depois o runbook segue na
fase 5.

### Se o datastore voltasse com os objetos antigos

Não é o caso deste runbook: o datastore não vai para o staging. Se um dia o K3s voltar com os
objetos, cada PVC antigo aponta para um diretório do `local-path` que o reinstall apagou, e o
`storageClassName` dele não muda. Por app: pause o Argo CD, pare o app, apague o PVC e o PV dele, e
siga 4.3.3 só para esse PVC; ao retomar, o Argo CD sobe o app no PVC novo.
