# Argo CD On Zamorak

`zamorak` is reconciled by Argo CD from the public `main` branch of
`https://github.com/FelipeMalacarne/gielinor.git`. Do not use `make apply` or
`make delete` with `CLUSTER=zamorak`; those targets fail before contacting the
cluster. `saradomin` is reconciled the same way, by `saradomin-root`.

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

With `CLUSTER=saradomin`, the command applies the cluster root and the
`saradomin-root` Application instead. It then runs `make cert-manager-issuers`,
which waits for cert-manager and applies the `ClusterIssuer`s and the
`saradomin-wildcard` Certificate from
`clusters/saradomin/infrastructure/cert-manager/issuers`. Argo CD does not
manage those resources.

## Root Applications

`saradomin-root` and `zamorak-root` each render `clusters/<cluster>`, and each
cluster root includes `argocd/`, so each root Application manages itself. A
change to `clusters/<cluster>/argocd/root-application.yaml`, such as its
`ignoreDifferences`, reaches the cluster through a normal sync after the merge
to `main`. Do not apply it by hand.

`make bootstrap-argocd` applies the raw `root-application.yaml` on every run.
That removes the common labels and the Argo CD `tracking-id` from the live
object until the next sync restores them.

The `argocd.argoproj.io/sync-options: Prune=false` annotation keeps Argo CD
from pruning a root Application whose manifest leaves the cluster root. A
pruned root would trigger its `resources-finalizer.argocd.argoproj.io` and
delete everything it manages. With the annotation, the root only stays
OutOfSync. The protection holds only while the annotation is on the live
object.

Two operations stay dangerous:

- A manual sync of a root Application with both **Replace** and **Force**
  runs `kubectl replace --force` on the root itself. The delete triggers the
  finalizer, which deletes everything the root manages. `Prune=false` does not
  cover this path. Do not combine Replace and Force on a root Application.
- A merged change to the root's own `spec` applies itself. If it turns off
  `automated` or `selfHeal`, or points `repoURL`, `targetRevision` or `path`
  elsewhere, reverting it on `main` no longer reaches the cluster. Recover with
  `make bootstrap-argocd`, which applies the file from your checkout.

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
