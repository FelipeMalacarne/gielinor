#!/usr/bin/env bash
# Gera, para a fase 4 da FEL-159, os PVCs nas classes novas e um Job de rsync por PVC, que copia
# o diretório do local-path guardado em /mnt/staging/pvcs/storage para o volume novo.
#
#   restore-pvcs.sh <pvcs.yaml> <pvs.yaml> <render.yaml> > restore.yaml
#
# pvcs.yaml e pvs.yaml são os `kubectl get -o yaml` da fase 2 (/mnt/staging/k8s); render.yaml é o
# `kustomize build` de clusters/saradomin/ com o PR C. A classe e o tamanho de cada PVC vêm do
# render; um PVC que não está nele (os de chart e de StatefulSet) vai para a ssd, com o tamanho de antes. Ficam de fora o Postgres, que
# volta do dump, e o media-library, cujo dataset já está no pool media.
# Passo a passo: ../saradomin-zfs-migration.md, fase 4.
set -euo pipefail

pvcs=${1:?pvcs.yaml} pvs=${2:?pvs.yaml} render=${3:?render.yaml}
staging=/mnt/staging/pvcs/storage

yq -r '.items[] | select(.metadata.namespace != "databases" and .metadata.name != "media-library")
  | .metadata.namespace + " " + .metadata.name + " " + .spec.volumeName' "$pvcs" |
while read -r ns name pv; do
  read -r class size < <(NS=$ns NAME=$name yq -r 'select(.kind == "PersistentVolumeClaim"
    and .metadata.namespace == env(NS) and .metadata.name == env(NAME))
    | .spec.storageClassName + " " + .spec.resources.requests.storage' "$render") || true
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
