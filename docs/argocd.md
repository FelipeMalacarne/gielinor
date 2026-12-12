# Argo CD On Zamorak

`zamorak` is reconciled by Argo CD from the public `main` branch of
`https://github.com/FelipeMalacarne/gielinor.git`. Do not use `make apply` or
`make delete` with `CLUSTER=zamorak`; those targets fail before contacting the
cluster. `saradomin` remains manually deployed through the existing Makefile
targets.

## Bootstrap

Bootstrap requires a local SOPS age private-key file. The key is placed in the
unmanaged `argocd-ksops-age-key` Secret and is never committed to this
repository.

```sh
make bootstrap-argocd CLUSTER=zamorak AGE_KEY_FILE="$SOPS_AGE_KEY_FILE"
```

The command installs Argo CD, waits for its CRDs and repo server, and creates
the `zamorak-root` Application. This single Application renders
`clusters/zamorak`, including encrypted manifests through KSOPS. Afterwards,
Argo CD polls `main` roughly every three to four minutes, syncs changes
automatically, repairs drift, and prunes resources removed from the cluster root.
The cluster root includes `argocd/`, so `zamorak-root` also manages itself: a
change to `root-application.yaml` reaches the cluster through a normal sync.
The bootstrap command only creates it the first time.

## Status

```sh
make argocd-apps CLUSTER=zamorak
make argocd-status CLUSTER=zamorak ARGOCD_APP=zamorak-root
```

The Application uses the `kustomize-ksops` plugin. A render failure or missing
age-key Secret leaves existing workload resources unchanged and is reported in
the `zamorak-root` Application status.

## UI Access

The Argo CD server is intentionally a `ClusterIP` Service. Access it from an
authorized machine with:

```sh
kubectl --context=zamorak -n argocd port-forward service/argocd-server 8080:443
```

Retrieve the generated initial password only when an administrator needs to log
in, then change it immediately through the Argo CD UI or CLI:

```sh
kubectl --context=zamorak -n argocd get secret argocd-initial-admin-secret -o go-template='{{.data.password | base64decode}}{{"\n"}}'
```

## Recovery

If KSOPS reports an age-key error, rerun the idempotent bootstrap target with the same local key:

```sh
make bootstrap-argocd CLUSTER=zamorak AGE_KEY_FILE="$SOPS_AGE_KEY_FILE"
```
