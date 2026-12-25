# Runners do GitHub Actions (ARC)

Os jobs do `FelipeMalacarne/mapa-do-acerto` rodam aqui, pelo
[actions-runner-controller](https://github.com/actions/actions-runner-controller) no modo scale
set: é a reserva dos runners do zaros (nix-config, rótulo `mapa-ci`). Os workflows rodam aqui
quando a variável do repositório manda (`gh variable set CI_RUNNER --body saradomin`; volta com
`gh variable delete CI_RUNNER`). Sem a variável, este scale set não recebe job.

Parado, o controller e o listener somam ~40 MiB e quase nada de CPU (medido em 2026-12-25), e não
há pod de runner.

## Por que

Desde 2026-12-12 os runners do GitHub recusam os jobs do repositório (privado) por cobrança: o job
falha em 2 s com "recent account payments have failed or your spending limit needs to be
increased". Runner próprio não entra nessa conta. Testado em 2026-12-25: um runner num container
no zaros pegou e terminou um job enquanto os do GitHub seguiam recusados, e o `ci.yml` inteiro
rodou nele (Nix, o Postgres de `services:`, o cache do Actions).

## Como funciona

- `controller.yaml`: o controller, em `arc-systems`. Ele também cria lá o listener do scale set,
  que mantém uma conexão longa com o GitHub. Nada entra pelo túnel nem pelo Traefik.
- `runners.yaml`: o scale set `saradomin`, em `arc-runners`. Para cada job chega um pod novo, que
  some quando o job termina (de 0 a 1 runner). O pod tem o runner e um sidecar `docker:dind`
  privileged, para os `services:` e o `docker buildx`. O namespace é `privileged` pelo mesmo
  motivo do `n8n-sandbox` (user namespaces não funcionam no k3s daqui: `apps/n8n-sandbox/README.md`).
- O runner instala o `xz-utils` na partida. A imagem oficial não o traz, e o
  `cachix/install-nix-action` precisa dele.
- `networkpolicy.yaml`: o runner, e os containers do dind, só saem para o DNS e a internet.
- `secrets.yaml` (SOPS): a GitHub App `arc-saradomin` (App ID 6387177, installation 197207430),
  com `Administration: read and write` no repositório. O ARC registra os runners com ela.

## Limites

Um runner por vez: o N95 tem 4 núcleos e 16 GB, dois terços já pedidos pelo resto do cluster. Os
jobs de um workflow entram na fila um atrás do outro. O runner pede 500m e 2 GiB (limite 2 CPU e
5 GiB); o dind pede 100m e 512 MiB (limite 1 CPU e 3 GiB, que inclui o Postgres em tmpfs dos
testes).

O limite de CPU existe porque, sem ele, o primeiro `go lint` tomou o nó (2026-12-25): o `compile`
em 2,1 núcleos e o `arc_prune` do ZFS em mais 1, com load 29 e 87% de pressão de CPU. O
`arc_prune` vem do Nix: cada pod desempacota o store inteiro num disco ZFS. Por isso o saradomin
é a reserva, e o runner do zaros, com o Nix do próprio host, é o principal.

Cada pod começa com o `/nix` vazio e baixa o devShell do cache.nixos.org. Se isso pesar, o próximo
passo é um volume para o `/nix` ou uma imagem com o Nix dentro.

## Conferir

```sh
kubectl --context saradomin -n arc-systems get pods
kubectl --context saradomin -n arc-runners get autoscalingrunnerset,ephemeralrunners
gh api repos/FelipeMalacarne/mapa-do-acerto/actions/runners -q '.runners[].name'
```

O scale set aparece em Settings → Actions → Runners do repositório. Para trocar a chave da App,
gere outra no GitHub, troque `github_app_private_key` no `secrets.dec.yaml` e criptografe de novo.
