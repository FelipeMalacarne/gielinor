# RustFS no saradomin

O [RustFS](https://github.com/rustfs/rustfs) é o object storage S3 de uso geral do saradomin,
no namespace `object-storage`. Qualquer app do cluster pode guardar arquivos nele em vez de
um volume próprio.

- **API S3 dentro do cluster:** `http://rustfs.object-storage.svc:9000`, região `us-east-1`
  e path-style (sem `RUSTFS_SERVER_DOMAINS`, o virtual-hosted-style não funciona).
- **Console:** `https://storage.saradomin.ftm.dev.br/rustfs/console/`, só pela LAN e pelo
  tailnet. O Ingress existe apenas no entrypoint `websecure` e o nome não está no túnel da
  Cloudflare. A raiz do mesmo host é a API S3, que o console chama pela própria origem, por
  isso não há redirect de `/` para o console.

## Credenciais

O usuário root fica no Secret `rustfs-root` (`secrets.yaml`, cifrado com SOPS). Para ver:

```sh
sops -d clusters/saradomin/infrastructure/rustfs/secrets.yaml
```

Use o root só no console. Cada app recebe o próprio usuário, com acesso apenas ao bucket
dele.

## Adicionar um app

1. No console, crie o bucket `<app>`.
2. Crie um usuário para o app, com uma política que dê leitura e escrita só em
   `arn:aws:s3:::<app>` e `arn:aws:s3:::<app>/*`.
3. Ponha a access key e a secret no Secret do próprio app (no namespace dele), junto com o
   endpoint `http://rustfs.object-storage.svc:9000`.

## Dados e backup

Os objetos ficam no PVC `rustfs-data` (`pvc.yaml`), um dataset de `rpool/k8s` na classe
`ssd`, com 50Gi (FEL-159). A classe é `Retain`: apagar o PVC deixa o dataset no pool, e os
objetos só somem quando alguém apaga o PV e o `ZFSVolume` dele. O sanoid do host tira um
snapshot diário do `rpool/k8s` e guarda sete.

Para crescer, aumente o `storage` do PVC: a classe tem expansão online. O que ele grava
conta na cota de 300G do `rpool/k8s`, junto com os outros volumes da `ssd`. Se o RustFS
virar um depósito grande, o lugar dele é a `hdd`: um PVC novo nela e uma cópia dos objetos,
com o RustFS parado.

É o modo de um disco só (SNSD), sem erasure coding, então um defeito no SSD perde tudo o que
não tiver backup.

Ainda não há backup. Ele vai ser por bucket, com um CronJob de `rclone copy` para o R2, só
para os buckets que precisam (dados que não dá para recriar). `copy`, não `sync`: os apps
gravam objetos imutáveis, e a cópia nunca apaga nada no R2.

## Versão

A imagem está fixada em `1.0.7` com digest. Use só tags estáveis, nunca `latest` nem
preview, e leia as notas de segurança antes de subir de versão: o projeto teve uma falha
crítica de autenticação no fim de 2025 (CVE-2025-68926, corrigida no 1.0.0-alpha.78).
