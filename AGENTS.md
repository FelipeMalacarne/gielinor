# Repository Guide

## Repository

- This is infrastructure as code for two K3s clusters: `saradomin` (home) and `zamorak` (Oracle Cloud). Kubernetes resources use Kustomize and KSOPS/SOPS; Terraform manages Cloudflare tunnels and DNS.
- `zamorak` runs on Oracle Cloud with 2 vCPUs, 12 GB RAM, and 200 GB storage; `saradomin` runs on an Intel N95 mini PC with 16 GB RAM and 512 GB storage. Keep these node limits in mind when setting workload resource requests.
- Treat `clusters/<cluster>/kustomization.yaml` as the deployment roots. A component is inactive unless it is transitively referenced there; for example, the `docling` resource is currently commented out.
- `README.md` documents the cluster-centric structure but still describes `saradomin` as deployed manually. Trust current cluster-root kustomizations and the Argo CD root applications in `clusters/<cluster>/argocd/` as the deployment authority.
- Apps and infrastructure do not all have identical `base/` and `overlays/` layouts. Follow the nearest working component instead of creating a presumed directory pattern.

## Render And Deploy

- There is no configured CI, test suite, linter, or formatter. Verify a manifest change by rendering its focused kustomization, then the affected cluster root:

  ```sh
  kustomize build --enable-alpha-plugins --enable-exec <component-or-overlay>
  kustomize build --enable-alpha-plugins --enable-exec clusters/<cluster>/
  ```

- Keep both Kustomize flags: overlays use executable KSOPS generators, so plain `kubectl kustomize` is not equivalent.
- Both clusters are reconciled by Argo CD. `saradomin-root` and `zamorak-root` track `clusters/<cluster>` on `main` with automated sync, prune, and self-heal, so merging to `main` is the deployment. Do not apply manifests by hand to roll out a change.
- `make apply` and `make delete` bypass Argo CD, target only `saradomin`, and reject `CLUSTER=zamorak` before cluster contact. Self-heal reverts anything that differs from `main`, so run them only when explicitly asked, and always name the target: `make apply CLUSTER=saradomin` or `make delete CLUSTER=saradomin`.
- Argo CD setup uses exactly `make bootstrap-argocd CLUSTER=<cluster> AGE_KEY_FILE=<path-to-age-key>` once or idempotently for recovery. Never run bootstrap merely to validate manifests; rendering remains the manifest validation method.
- The Grafana chart loads dashboards, datasources, and alerting provisioning only in init containers. A change to those ConfigMaps or Secrets reaches Grafana only after a pod restart, so bump `gielinor.felipe/observability-config` in `clusters/saradomin/infrastructure/observability/helmchart.yaml` in the same change.
- Helm-managed infrastructure uses the K3s `helm.cattle.io/v1` `HelmChart` CRD, not direct `helm install` commands.

## Secrets And Terraform

- For a secret-bearing overlay, locate its active `ksops.yaml` and edit a local `secrets.dec.yaml` beside the referenced `secrets.yaml`; do not infer the path from the component root. Commit only the SOPS-encrypted `secrets.yaml`. Rendering requires the matching age private key outside this repository.
- `.gitignore` does not protect already tracked files. Check with `git ls-files '*secrets.dec.yaml'`; never expose or stage decrypted values, and treat cleanup or credential rotation as separate security work.
- `make encrypt` and `make decrypt` process the entire repository and redirect directly to destination files, so a SOPS failure can leave a destination truncated. For one secret, encrypt to a temporary file and replace the active `secrets.yaml` only after success.
- Terraform targets source the gitignored local `r2-secrets.sh` for the R2 state backend. Use `make tf-init`, then `make tf-plan`. `make tf-apply` computes a fresh interactive plan rather than applying the prior plan output; review it again before approval.
- `terraform/*.tfvars`, Terraform state, `.terraform/`, and `.terraform.lock.hcl` are ignored. Keep credentials and generated state artifacts out of commits.
- Public hostname changes can span an app `Ingress` and `terraform/cloudflare/main.tf`, which owns tunnel ingress rules and DNS records; check both layers.
