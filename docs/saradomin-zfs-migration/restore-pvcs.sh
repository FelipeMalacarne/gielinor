#!/usr/bin/env bash
# Gera, para a fase 4 da FEL-159, os PVCs nas classes novas e um Job de rsync por PVC, que copia
# o diretório do local-path guardado em /mnt/staging/pvcs/storage para o volume novo.
#
#   restore-pvcs.sh <pvcs.yaml> <pvs.yaml> <render.yaml> > restore.yaml
#
# pvcs.yaml e pvs.yaml são os `kubectl get -o yaml` da fase 2 (/mnt/staging/k8s); render.yaml é o
# `kustomize build` de clusters/saradomin/ com o PR C. A classe e o tamanho de cada PVC vêm do
# render: do próprio PVC, ou, nos de chart e de StatefulSet, dos values do chart. Um PVC que não
# está em nenhum dos dois vai para a ssd, com o tamanho de antes. Ficam de fora o Postgres, que
# volta do dump, e o media-library, cujo dataset já está no pool media.
# Passo a passo: ../saradomin-zfs-migration.md, fase 4.
set -euo pipefail

pvcs=${1:?pvcs.yaml} pvs=${2:?pvs.yaml} render=${3:?render.yaml}
staging=/mnt/staging/pvcs/storage
kps='select(.kind == "HelmChart" and .metadata.name == "kube-prometheus-stack") | .spec.valuesContent | from_yaml'
loki='select(.kind == "HelmChart" and .metadata.name == "loki") | .spec.valuesContent | from_yaml'
n8n='select(.kind == "Secret" and .metadata.name == "n8n-sandbox-values") | .data."values.yaml" | sub("\s+"; "") | @base64d | from_yaml'

yq -r '.items[] | select(.metadata.namespace != "databases" and .metadata.name != "media-library")
  | .metadata.namespace + " " + .metadata.name + " " + .spec.volumeName' "$pvcs" |
while read -r ns name pv; do
  # Os PVCs de chart e de StatefulSet não estão no render como PVC. A classe e o tamanho deles
  # vêm dos values do chart, que estão no render: o Helm e o StatefulSet adotam o PVC só se os
  # dois baterem, porque a classe não muda e o tamanho não diminui.
  case $ns/$name in
    observability/kube-prometheus-stack-grafana)
      q="$kps | .grafana.persistence | .storageClassName + \" \" + .size" ;;
    observability/prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0)
      q="$kps | .prometheus.prometheusSpec.storageSpec.volumeClaimTemplate.spec | .storageClassName + \" \" + .resources.requests.storage" ;;
    observability/storage-loki-0)
      q="$loki | .singleBinary.persistence | .storageClass + \" \" + .size" ;;
    n8n-sandbox/n8n-sandbox-api)
      # 1Gi é o padrão do chart 0.14.1, que os values não mudam.
      q="$n8n | .api.persistence | .storageClass + \" \" + (.size // \"1Gi\")" ;;
    *) q= ;;
  esac
  if [ -n "$q" ]; then
    read -r class size < <(yq -r "$q" "$render")
    [ -n "$class" ] && [ "$class" != null ] && [ -n "$size" ] && [ "$size" != null ] ||
      { echo "sem classe ou tamanho nos values para $ns/$name" >&2; exit 1; }
  else
    read -r class size < <(NS=$ns NAME=$name yq -r 'select(.kind == "PersistentVolumeClaim"
      and .metadata.namespace == env(NS) and .metadata.name == env(NAME))
      | .spec.storageClassName + " " + .spec.resources.requests.storage' "$render") || true
  fi
  class=${class:-ssd}
  dir=$(PV=$pv yq -r '.items[] | select(.metadata.name == env(PV)) | (.spec.hostPath.path // .spec.local.path)' "$pvs")
  [ -n "$dir" ] || { echo "sem PV $pv para $ns/$name" >&2; exit 1; }
  job=restore-$(printf '%s/%s' "$ns" "$name" | sha1sum | cut -c1-10)

  # Os rótulos e as anotações do Helm ficam: sem eles, o Helm recusa adotar o PVC do chart.
  NS=$ns NAME=$name CLASS=$class SIZE=${size:-} yq '.items[]
    | select(.metadata.namespace == env(NS) and .metadata.name == env(NAME))
    | {"apiVersion": "v1", "kind": "PersistentVolumeClaim",
       "metadata": {"name": .metadata.name, "namespace": .metadata.namespace,
         "labels": (.metadata.labels // {}),
         "annotations": ((.metadata.annotations // {}) | with_entries(select(.key | test("^meta\.helm\.sh/"))))},
       "spec": {"accessModes": .spec.accessModes, "storageClassName": env(CLASS),
         "volumeMode": .spec.volumeMode, "resources": {"requests": {"storage": ((strenv(SIZE) | select(. != "")) // .spec.resources.requests.storage)}}}}
    | split_doc' "$pvcs"
  echo '---'
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $job
  namespace: $ns
  labels:
    gielinor.felipe/restore: fel-159
  annotations:
    gielinor.felipe/restore-pvc: $name
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      nodeSelector:
        kubernetes.io/hostname: saradomin
      containers:
        - name: rsync
          image: alpine:3.23.8
          command:
            - sh
            - -euc
            - |
              apk add --no-cache rsync
              rsync -aHAX --numeric-ids /src/ /dst/
              rsync -aHAXn --numeric-ids --itemize-changes /src/ /dst/ > /tmp/check
              if [ -s /tmp/check ]; then head -n 50 /tmp/check; exit 1; fi
              echo RESTORE-OK $ns/$name
          volumeMounts:
            - name: src
              mountPath: /src
              readOnly: true
            - name: dst
              mountPath: /dst
      volumes:
        - name: src
          hostPath:
            path: $staging/${dir##*/}
            type: Directory
        - name: dst
          persistentVolumeClaim:
            claimName: $name
---
EOF
done
