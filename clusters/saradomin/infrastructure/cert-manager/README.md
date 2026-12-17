# Saradomin certificates

cert-manager issues a public wildcard certificate for
`*.saradomin.ftm.dev.br` through a Cloudflare DNS-01 challenge. The internal
services remain private: the public `*.saradomin.ftm.dev.br` record points at the
LAN address, and the challenge only adds temporary `_acme-challenge` TXT records.

## Cloudflare token

Create a token restricted to the `ftm.dev.br` zone with:

- `Zone / DNS / Edit`
- `Zone / Zone / Read`

The ignored `secrets.dec.yaml` file beside this README contains a placeholder.
Replace only the `api-token` value, then encrypt this one secret safely:

```sh
cd clusters/saradomin/infrastructure/cert-manager
tmp=$(mktemp ./secrets.yaml.XXXXXX)
sops --encrypt secrets.dec.yaml > "$tmp" && mv "$tmp" secrets.yaml
```

Never commit `secrets.dec.yaml`. Confirm that only the encrypted `secrets.yaml`
is staged.

## Certificate flow

The cert-manager Helm release installs its CRDs. `make cert-manager-issuers`
waits for those CRDs and the cert-manager Deployments, then applies the
dependent resources from `issuers/`. `make apply CLUSTER=saradomin` and
`make bootstrap-argocd CLUSTER=saradomin` both finish with it:

- staging and production Cloudflare `ClusterIssuer` resources;
- a production `Certificate` that writes `saradomin-wildcard-tls` in the
  `networking` namespace.

Traefik's cluster-wide `default` `TLSStore`, backed by that Secret, remains
part of the Traefik HelmChart.

The issuers and certificate are intentionally separate from the Helm release:
Helm cannot render those custom resources in the same install that creates the
cert-manager CRDs. Argo CD does not manage them either. Without them, Traefik
serves `TRAEFIK DEFAULT CERT`.

The previous `*.saradomin` compatibility names are not covered by a public
certificate. Use the canonical `*.saradomin.ftm.dev.br` names for trusted HTTPS.
