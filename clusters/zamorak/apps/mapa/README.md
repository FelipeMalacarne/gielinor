# mapa-do-acerto no zamorak

Este diretório é o lado do cluster (ADR-017 do mapa): `Application` do Argo CD
apontando para `deploy/k8s/overlays/zamorak` do repositório do mapa, `Database` CNPG,
e os Secrets. Como o app roda (Deployments, migration, Ingress, ConfigMap) está no
repositório do mapa e é atualizado pelo CI dele a cada merge na `main`.

## Ativar (uma vez)

1. **Segredos.** `sops clusters/zamorak/apps/mapa/secrets.yaml` e troque todo
   `CHANGE_ME`: senha do banco (nos dois Secrets), endpoint e credenciais do R2
   (bucket `mapa-do-acerto`), `API_CURSOR_SECRET` (`openssl rand -hex 32`),
   `API_INTERNAL_TOKEN` (o mesmo vai para o Worker do web) e a deploy key só-leitura
   do repositório do mapa (`ssh-keygen -t ed25519 -f mapa-argocd -N ''`; a pública
   em Settings → Deploy keys do mapa, a privada aqui).
   A imagem no GHCR é privada e a deploy key não serve para registry: em
   `sops clusters/zamorak/apps/mapa/ghcr-pull-secret.yaml` troque `CHANGE_ME` por um
   token clássico do GitHub com escopo `read:packages`. Ele entra como `imagePullSecret`
   da ServiceAccount `default` do namespace (`serviceaccount.yaml`).
2. **Cloudflare.** Zona `mapadoacerto.com.br` na conta; `mapa_zone_id` no tfvars;
   `make tf-plan` / `make tf-apply` cria o CNAME `api.` para o túnel e a regra de
   ingress. Regra de WAF na zona bloqueando `api.mapadoacerto.com.br` sem o header
   `X-Internal-Token` (pelo painel por enquanto). Domínio público do R2 em
   `assets.mapadoacerto.com.br`.
3. **Ligar.** Descomente `apps/mapa` em `clusters/zamorak/kustomization.yaml`. O role
   `mapa` em `apps/postgres/cluster.yaml` e o namespace `mapa` já entram junto.
4. Confira: `argocd app get mapa`; o Job `mapa-migrate` roda como PreSync e os
   Deployments `mapa-api` e `mapa-worker` sobem com uma réplica cada.

Antes do crawl completo: aumentar o volume do `postgres-main` (10 Gi hoje) e ligar o
backup Barman para o R2 (ADR-015 e ADR-017 do mapa).

## MCP de admin (ADR-076 do mapa)

O MCP de admin responde em `https://mapa-mcp.ftm.dev.br/mcp`. O túnel e o DNS estão em
`terraform/cloudflare/main.tf`, e o Ingress fica no repositório do mapa. Ele liga quando o
`mapa-env` tem estas chaves:
- `MCP_OIDC_AUDIENCE`: o project ID do projeto `mapa` no Zitadel;
- `MCP_OIDC_SCOPES`: `openid offline_access` e o escopo de audiência desse projeto
  (`urn:zitadel:iam:org:project:id:<ID>:aud`). Sem `offline_access`, o Zitadel não emite
  refresh token, e o conector do claude.ai perde o login quando o access token vence.

O issuer e a URL pública ficam no ConfigMap do overlay. Para desligar o MCP, apague
`MCP_OIDC_AUDIENCE` e `MCP_SERVICE_TOKENS` juntos: com os tokens e sem a audiência, a API
não sobe.

Quem entra:
- **Pessoas**, pelo Zitadel, conforme o papel em `users.role` do banco (ADR-097 do mapa).
  O `mapa admin grant` concede o papel; o Secret não decide.
- **Bots do Orca**, por um token de serviço (ADR-107 do mapa). `MCP_SERVICE_TOKENS` guarda só
  o sha256 de cada token, como `ops:<sha256>`, uma entrada por token. O token em si fica
  cifrado no nix-config (`secrets/mapa-mcp.yaml`). `mapa mcp token new <bot>` gera os dois.
  - Para revogar, tire a entrada e faça o merge. Depois, confira
    `kubectl -n mapa rollout status deploy/mapa-api` e o 401 com o token revogado. Se o pod
    novo não sobe, o velho segue aceitando o token (`docs/operacao.md` do mapa, "Os bots no MCP").
  - Para trocar sem queda, ponha a entrada nova ao lado da velha, troque o token no
    nix-config e só então tire a velha.

O `mapa-api` e o `mapa-worker` têm a anotação `secret.reloader.stakater.com/reload: mapa-env`.
Quando o `mapa-env` muda, o Reloader (`infrastructure/reloader`) reinicia os dois sozinho.
