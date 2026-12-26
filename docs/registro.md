# Registro e acesso na interNuvem

Guia operacional: como a imagem gerada é publicada, cadastrada como template do
CloudStack e usada (senha + chave SSH). Valido em produção na interNuvem
(Apache CloudStack 4.11 sobre XenServer) com Debian 13 (trixie).

## 1. Publicar o `.vhd`

O `registerTemplate` baixa a imagem a partir de uma URL HTTP. Restrições da
plataforma:

- o CloudStack 4.11 só aceita a URL do template nas portas **80, 8080 ou 443**
  (outra porta → `errorcode 431`);
- o download é feito pelo **SSVM** (Secondary Storage VM), não pela sua máquina
  — o servidor de imagem precisa ser alcançável a partir dele.

Na interNuvem o `.vhd` é servido por um nginx interno (`template-uploader`,
`/var/www/html`) e exposto no DNAT `200.144.254.225:8080 → :80`. Antes de
registrar, confira o sha256 no servidor:

```bash
sha256sum image_trixie_internuvem_amd64.vhd
# 7fb9953cb37b3eee94668d612bd63f884d84d528713e1d1be9df061bc2c375c8
```

> A rota alternativa de upload direto (`getUploadParamsForTemplate` + POST ao
> Netty do SSVM) **não funciona** na interNuvem: a transferência completa, mas
> o `postUpload` devolve `502` e o template fica em `UploadError`. Use a URL.

## 2. Cadastrar o template por URL

API `registerTemplate` (chamada/assinada pela sessão do usuário na interNuvem);
parâmetros que funcionaram:

```
command=registerTemplate
name=Vibe Debian 13
displaytext=Debian 13 trixie genericcloud custom
zoneid=<zoneid>
url=http://200.144.254.225:8080/image_trixie_internuvem_amd64.vhd
format=VHD
ostypeid=f36a47fd-8231-4895-9eba-9c53bbadcd8f   # Other Linux (64-bit)
hypervisor=XenServer
requireshvm=true
isextractable=true
passwordenabled=true
isdynamicallyscalable=false
sshkeyenabled=true
bits=64
checksum=%7BSHA-256%7D7fb9953c...2c375c8
ispublic=false
```

Notas:

- o `checksum` é `{SHA-256}<hash>` com as chaves URL-encoded (`%7B`/`%7D`); o
  CloudStack guarda o hash puro (64 hex);
- o download **não** é um async job — acompanhe o status em `listTemplates`
  (fica `Ready` quando concluir);
- se um registro falhar/travar, `deleteTemplate` de template em estado de erro
  pode falhar com `530` (bug conhecido da série CLOUDSTACK-7640); nesses casos
  renomeie (`updateTemplate`) e deixe como entulho inerte até a equipe da
  plataforma limpar.

## 3. Senha (`passwordEnabled`)

A senha **não é gerada dentro do guest**. O mecanismo é:

1. o datasource `CloudStack` do cloud-init descobre o IP da **Virtual Router**
   (lease DHCP / DNS `data-server` / gateway padrão);
2. busca a senha em `http://{VR}:8080` com o header
   `DomU_Request: send_my_password`;
3. se houver senha, aplica `ssh_pwauth: True` + `chpasswd` no usuário default
   (`debian`).

Consequências práticas:

- a senha só existe se o template estiver com `passwordenabled=true` **já no
  deploy** — flip posterior não retroage numa instância já criada;
- a senha é gerenciada/visualizada no portal interNuvem (da instância); dentro
  do guest ela vem da VR;
- testado: a senha funcionou no console (terminal) da instância no CloudStack.

## 4. Chave SSH

- Cadastro via `registerSSHKeyPair` (`name` + `publickey`).
- **Gotcha**: o validador do 4.11 rejeita **ed25519** com `Public key is
  invalid` (`cserrorcode 4350`) — cadastre **RSA** (ex.:
  `ssh-keygen -t rsa -b 4096`).
- No deploy, referencie `keypair=<nome>`; a chave chega ao guest pelos
  metadados (`public-keys`) via VR.
- Testado: login por chave via SSH funcionou.

## 5. Flags do template (validadas)

| Parâmetro | Valor | Observação |
|---|---|---|
| `ostypeid` | `f36a47fd-8231-4895-9eba-9c53bbadcd8f` | Other Linux (64-bit) |
| `isextractable` | `true` | |
| `requireshvm` | `true` | PVHVM no XenServer |
| `passwordenabled` | `true` | liga a senha via VR |
| `sshkeyenabled` | `true` | liga a chave SSH |
| `isdynamicallyscalable` | `false` | a interNuvem não tem esse recurso |
| `bits` | `64` | a plataforma mostra `0` para todos os templates |
| disk offering | ≥ 3 GiB | tamanho virtual da imagem |

## 6. Validação em produção (2026-12-26)

VM deployada a partir do template: hostname via cloud-init ✓, senha no console
✓, chave SSH ✓, attach de disco ✓.