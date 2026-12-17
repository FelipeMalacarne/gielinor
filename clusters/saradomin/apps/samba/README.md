# Samba no saradomin

Compartilha o `media-library` (`downloads/`, `media/` e `switch/`) como uma pasta de rede, para
navegar, mover, renomear e apagar pelo Dolphin (zaros) e pelo Finder (MacBook). Roda no namespace
`media`, ao lado do FileBrowser, que monta o mesmo volume (a classe `hdd` é `shared`).

- **Imagem:** `ghcr.io/servercontainers/samba`, variante `smbd-only` (Samba 4.23.14 sobre Alpine
  3.25), fixada por digest. É mantida (build com push frequente), traz `vfs_fruit` e
  `streams_xattr` e não traz nmbd, avahi nem wsdd2. Só os binários do Samba são usados: o
  `smb.conf` e o start vêm do `configmap.yaml`, porque o entrypoint da imagem exige root.
- **Privilégio:** uid/gid 1001, `runAsNonRoot`, `drop: ALL`, sem capabilities, sem
  `allowPrivilegeEscalation`, raiz somente leitura e sem fsGroup (num volume ZFS o kubelet
  mudaria o dono do 3Ti inteiro). O smbd escuta na 4450 (sem root não abre a 445) e o Service
  traduz 445 -> 4450. Tudo o que o Samba cria nasce 1001:1001, como no resto da stack, então
  Sonarr, Radarr e qBittorrent continuam enxergando e gravando.
- **Protocolo:** SMB3 no mínimo, sem NetBIOS, sem convidado, `restrict anonymous = 2`. Um único
  usuário, `felipe`, com a senha no Secret `samba-credentials`.

## Credenciais

```sh
sops -d clusters/saradomin/apps/samba/secrets.yaml
```

`SMB_USER` e `SMB_PASSWORD` ficam em `stringData`. Para trocar a senha, edite com
`sops clusters/saradomin/apps/samba/secrets.yaml` e deixe o Argo sincronizar; o pod só lê o
Secret ao iniciar, então reinicie o Deployment `samba` depois.

## Como conectar

Dois endereços, o mesmo compartilhamento (`saradomin`):

| Onde | Endereço |
| --- | --- |
| Em casa (LAN) | `smb://10.10.0.10/saradomin` |
| Fora (tailnet) | `smb://saradomin-smb/saradomin` (MagicDNS: `saradomin-smb.osiris-fish.ts.net`) |

**Dolphin (zaros):** na barra de endereço, `smb://10.10.0.10/saradomin`; usuário `felipe` e a
senha acima. Marque para lembrar a credencial. Pelo terminal: `smbclient //10.10.0.10/saradomin -m SMB3 -U felipe`.

**Finder (MacBook):** Ir > Conectar ao Servidor (Cmd+K), `smb://10.10.0.10/saradomin`,
"Usuário registrado", `felipe` e a senha; marque "Lembrar esta senha no Keychain". Fora de casa,
use o endereço do tailnet com o Tailscale ligado.

## Como o acesso funciona

- **LAN:** o Service `samba-lan` (`LoadBalancer`) usa o ServiceLB do k3s, como o `aerofoil-lan` e o
  `traefik-lan`, e publica a 445 em `10.10.0.10`. O tráfego é DNAT para o pod, passa pelo FORWARD
  e não pela cadeia INPUT do firewall do host, então não precisa abrir a 445 no NixOS (o
  `aerofoil-lan` na 8465 funciona do mesmo jeito). `externalTrafficPolicy: Local` mantém o IP do
  cliente nos logs.
- **Tailnet:** o Service `samba-tailnet` (`loadBalancerClass: tailscale`) faz o operador criar o
  proxy `saradomin-smb`, como o `telemetry-gateway`. Se a ACL do tailnet restringir portas,
  libere a TCP 445 para `tag:k8s` (o proxy herda a tag padrão do operador).

## Cuidados

- **Hardlinks:** o Radarr/Sonarr importam com hardlink de `downloads/` para `media/`. Apagar o
  arquivo em `media/` só remove um nome: a cópia em `downloads/` continua ocupando o espaço
  até o qBittorrent removê-la (fim do seeding ou remoção manual do torrent). Para liberar o
  espaço de verdade, apague os dois nomes, ou remova o item pelo Radarr/Sonarr/qBittorrent.
- **Pelo Samba, o *arr não fica sabendo:** renomear ou mover arquivos que Radarr, Sonarr ou
  qBittorrent gerenciam os deixa "faltando" lá. Prefira mexer no que eles não controlam
  (`switch/`) e use o Samba nos demais casos para conferir, copiar ou limpar.
- **Finder:** o `.DS_Store` é vetado; o `vfs_fruit` guarda os metadados como xattr, sem
  arquivos `._*`.
