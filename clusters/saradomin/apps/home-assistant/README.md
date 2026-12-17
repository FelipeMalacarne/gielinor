# Home Assistant no saradomin

O [Home Assistant](https://www.home-assistant.io) roda em `https://home.saradomin.ftm.dev.br`, no
namespace `automation`. Fica só pela LAN e pelo tailnet: o Ingress existe apenas no entrypoint
`websecure`, e o nome não está no túnel da Cloudflare (`terraform/cloudflare/main.tf`). O registro
público `*.saradomin.ftm.dev.br`, que aponta para o IP da LAN, e o certificado wildcard já cobrem o
nome. O login é o do próprio Home Assistant.

## Rede do host

O pod roda com `hostNetwork`, porque o pacote do Wake-on-LAN é broadcast e não sai da rede de pods.
Com isso, a porta 8123 fica no próprio saradomin, e o firewall do NixOS bloqueia o Traefik. O
`hosts/saradomin/settings.nix` do nix-config libera a porta só para a rede de pods (`10.42.0.0/16`),
como faz com as métricas do Blocky. Sem essa regra, o Ingress responde 504.

## Configuração

O `configuration.yaml` está no Git e entra no pod por um ConfigMap, montado só leitura. Ele tem o
switch do zaros. O resto (local, integrações, usuários, automações e a rede) é feito pela interface
e fica no PVC `home-assistant-data`. Os editores de automações, scripts e cenas gravam em
`automations.yaml`, `scripts.yaml` e `scenes.yaml`, e o initContainer cria esses arquivos se
faltarem.

Desde a 2026.11, a configuração HTTP fica em Configurações › Sistema › Rede, e não no YAML. Lá estão
o `X-Forwarded-For` ligado e a rede de pods (`10.42.0.0/16`) como proxy confiável, porque o Traefik
chega pelo IP do pod. Num PVC novo, sem essa configuração, o Home Assistant responde 400 a tudo que
passa pelo Traefik. Nesse caso, abra `http://100.106.58.87:8123` pelo tailnet (o firewall do
saradomin confia no `tailscale0`) e configure a rede por lá.

O switch `zaros` liga o zaros pelo Wake-on-LAN, suspende pelo SSH e mostra o estado pelo ping em
`10.10.0.20`. Esse IP precisa ser fixo no DHCP do roteador; se mudar, o switch mostra o zaros
desligado mesmo ligado, e o SSH não chega nele.

Para suspender, o Home Assistant entra no zaros como `felipe`, com a chave do Secret
`home-assistant-ssh` (`secrets.yaml`). No zaros, o `authorized_keys` prende essa chave ao comando
`sudo systemctl suspend`, e o sudo libera só esse comando sem senha (`hosts/zaros/settings.nix` do
nix-config). Com a chave, não dá para abrir um shell. A chave pública fica em
`keys/home-assistant.pub` do nix-config, e a chave de host do zaros fica fixada em `known_hosts`.
Se o zaros for reinstalado, atualize o `known_hosts` com o `/etc/ssh/ssh_host_ed25519_key.pub`
novo.

O PVC é `ssd`, um dataset em `rpool/k8s` com o snapshot diário do sanoid. A cópia fora do SSD
depende da réplica no `tank` (FEL-159, fase 5). Os backups do próprio Home Assistant
(Configurações › Sistema › Backups) ficam no mesmo volume.

A versão está fixada no `deployment.yaml`, e o Renovate a atualiza (`renovate.json` na raiz). Os
patches entram com automerge. A versão de cada mês vira um PR esperando revisão: leia as breaking
changes nas notas antes do merge.

## Ativar (uma vez)

1. **nix-config.** Aplique no saradomin, para a regra da porta 8123 entrar, e no zaros, para a
   chave do Home Assistant e a regra do sudo entrarem.
2. **Cluster.** Com o merge na `main`, o `saradomin-root` sobe o app.
3. **Dono.** Abra `https://home.saradomin.ftm.dev.br` e crie a conta de dono logo depois do deploy:
   até ela existir, quem abrir o endereço primeiro cria o dono. No onboarding, a localização da casa
   cria a integração de clima (Met.no).
4. **Celular.** No app Companion, use o mesmo endereço. Fora de casa, ele funciona pelo tailnet.
