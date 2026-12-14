# Glance no saradomin

O [Glance](https://github.com/glanceapp/glance) é o dashboard inicial do saradomin, em
`https://glance.saradomin.ftm.dev.br`, no namespace `dashboard`. Fica só pela LAN e pelo
tailnet: o Ingress existe apenas no entrypoint `websecure` e o nome não está no túnel da
Cloudflare (`terraform/cloudflare/main.tf`), então não há nada a aplicar no Terraform. O
registro público `*.saradomin.ftm.dev.br`, que aponta para o IP da LAN (`10.10.0.10`), e o
certificado wildcard já cobrem o nome novo.

O Glance não tem login próprio aqui, como os outros painéis internos; quem chega nele
já está na LAN ou no tailnet. Não usa secrets cifrados.

## Página Saradomin

- **Busca** no topo (DuckDuckGo, com os atalhos `!yt`, `!gh`, `!r` e `!k8s`).
- **Clima** de Erechim (Open-Meteo) e **mercado**: MUND11 e dólar em reais, pelo Yahoo
  Finance. Para trocar o ativo (por exemplo pelo `VT`), use o símbolo do Yahoo; os da B3
  levam `.SA`, como `MUND11.SA`.
- **Relógio**, **calendário** e **server-stats**: CPU (load average), memória, temperatura e o
  uso do disco do `/data` do host, montado só leitura no pod.
- **Pendências**: um to-do salvo no navegador (localStorage), não no cluster.
- **Clusters**: saradomin e zamorak lado a lado, numa consulta só ao Prometheus daqui
  (o zamorak manda as métricas por remote write, com o label `cluster`): CPU, memória, disco
  raiz, pods rodando e com problema, restarts em 24h, rede, consumo pelo RAPL (só o
  saradomin tem) e há quanto tempo o nó está ligado.
- **Plataforma**: as Applications do Argo CD (sync, saúde, revisão e último sync), o
  `postgres-main` (réplicas prontas e há quanto tempo foi o último backup concluído no R2,
  em vermelho depois de 36h ou se o mais recente falhou) e os certificados do cert-manager
  (dias até vencer, em vermelho abaixo de 14). Vem da API do Kubernetes; veja abaixo.
- **Alertas** e **Pods com problema**: o Alertmanager está desligado, então os alertas vêm
  de `/api/v1/alerts` do próprio Prometheus (só os disparados, sem o `Watchdog`); os pods são
  os `Pending`/`Failed`/`Unknown` e os containers em `CrashLoopBackOff` ou com erro de imagem.
- **Serviços**: monitor checado direto nos Services do cluster, sem passar pelo Traefik. O
  Blocky, o DNS da casa, roda no host: o check vai em `10.10.0.10:4000/metrics`, e o card abre
  o dashboard dele no Grafana. O qBittorrent fica só nos favoritos, porque a NetworkPolicy dele
  libera a Web UI apenas para Sonarr, Radarr e Traefik.
- **Favoritos** do saradomin, do zamorak e dos painéis de fora (GitHub, Cloudflare, Tailscale,
  Oracle Cloud).
- **Releases** das peças que rodam aqui. Sem token, a API do GitHub permite 60 requisições
  por hora; com o cache de 6h, a lista cabe com folga.

## Página Notícias

Blogs (selfh.st, Kubernetes e Cloudflare), Hacker News, Lobsters e os subreddits
r/selfhosted, r/homelab e r/kubernetes. O Reddit às vezes bloqueia acesso sem login; se a aba dele mostrar erro, o
resto da página não é afetado.

## Acesso à API do Kubernetes

O widget Plataforma lê a API com a ServiceAccount `glance` (`rbac.yaml`), que só tem `get` e
`list` em Applications do Argo CD, Clusters e Backups do CNPG e Certificates do cert-manager;
nada de Secrets nem de escrita. O token vem do Secret `glance-k8s-token`, do tipo
`service-account-token`: o Kubernetes preenche o token e o `ca.crt`, e nada disso fica no Git.
O token montado automaticamente não serve porque vence, e o Glance só lê o arquivo quando sobe.

O pod confia na CA do cluster pelo `SSL_CERT_DIR`, que soma a pasta do Secret às CAs do sistema.
Para revogar o acesso, apague o Secret `glance-k8s-token` no namespace `dashboard`; o Argo CD
cria outro, com um token novo, e basta reiniciar o pod.

## Mudando a config

Edite `glance.yml`. O `configMapGenerator` põe o hash do conteúdo no nome do ConfigMap, então
o pod reinicia com a config nova quando o Argo CD sincroniza a `main`.

Para validar antes, com o binário do Glance (o mesmo da imagem):

```sh
glance -config clusters/saradomin/apps/glance/glance.yml config:validate
```

Uma config inválida faz o Glance sair na hora em que sobe, e a readiness segura o pod antigo.

Os widgets `custom-api` usam templates Go; um erro neles aparece dentro do próprio widget, não
derruba o Glance. A referência das funções está em
[docs/custom-api.md](https://github.com/glanceapp/glance/blob/main/docs/custom-api.md).

## Disco novo

O server-stats mostra o disco montado em `/data` no host. Se um disco novo passar a ser o
`/data`, ele aparece sem mudança aqui. Se for montado em outro caminho (por exemplo
`/mnt/exos`), adicione um `hostPath` somente leitura no `deployment.yaml`, montado no mesmo
caminho, e o mesmo caminho em `mountpoints` no `glance.yml`, com `hide: false`.
