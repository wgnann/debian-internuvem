# Debian Internuvem

Customização da [imagem oficial do Debian para nuvem](https://cloud.debian.org/images/cloud/)
(variante `genericcloud`) para uso na nuvem interNuvem (internuvem.usp.br,
Apache CloudStack 4.11 sobre XenServer).

Em vez de construir a imagem do zero (FAI/debootstrap), o pipeline **baixa a
imagem oficial mais recente e a customiza** via cloud-init (seed NoCloud),
inicializando uma VM local no QEMU/KVM dentro do Apptainer — sem root na
máquina de build.

A abordagem histórica via FAI está preservada no branch `fai` deste
repositório.

## Como usar

Requisitos na máquina de build:

* `apptainer` ([instalação](https://apptainer.org/docs/admin/latest/quick_start.html));
* `curl` e utilitários básicos (bash, sed, base64, sha256sum/sha512sum);
* acesso a `/dev/kvm` (fortemente recomendado; sem ele o build funciona via
  emulação TCG, bem mais lento);
* user namespaces desprivilegiados ou `fakeroot` (para o build único do SIF).

Gerar a imagem:

```bash
./scripts/build-internuvem-vhd.sh
```

O script:

1. baixa o `genericcloud` mais recente do Debian para a suite escolhida
   (`--dist trixie`, padrão) e confere o SHA512 publicado;
2. baixa o `.deb` pinado do `xe-guest-utilities` (v8.4.0, de
   <https://github.com/xenserver/xe-guest-utilities/releases>) para
   `localdebs/`, se ainda não existir;
3. monta (uma única vez) o SIF do Apptainer com a toolchain qemu
   (`container/qemu-tools.def`);
4. monta um seed NoCloud a partir de `seed/` e inicializa a imagem no QEMU:
   o cloud-init aplica as customizações, limpa o estado e desliga a VM;
5. converte o resultado para VHD dinâmico:
   `build/image_trixie_internuvem_amd64.vhd`;
6. verifica a imagem (inspeção offline com debugfs + boot de prova do
   console serial) e grava `build/verify-*.txt` e `build/boot*.log`.

Opções: `--dist`, `--arch`, `--workdir`, `--no-boot-test`, `--keep-work`.

Testado com o Debian 13 (trixie).

## O que a customização aplica (fontes em `seed/`)

* `/etc/cloud/ds-identify.cfg` → `datasource: CloudStack` (o cloud-init não
  detecta CloudStack por padrão);
* `/etc/default/grub` → console serial exato:
  `GRUB_CMDLINE_LINUX="console=tty0 console=ttyS0,115200 earlyprintk=ttyS0,115200 consoleblank=0"`,
  `GRUB_TERMINAL_OUTPUT="console serial"`,
  `GRUB_SERIAL_COMMAND="serial --speed=115200"`, `GRUB_TIMEOUT=5`;
* `/etc/default/grub.d/15_timeout.cfg` → `GRUB_TIMEOUT=5` (a imagem oficial
  define `0` nesse arquivo, que é fonte **depois** de `/etc/default/grub` e
  sobrescreveria o valor 5);
* `serial-getty@ttyS0` habilitado → prompt de login no console serial;
* `xe-guest-utilities` 8.4.0 (pacote oficial do projeto Xen, sha256
  conferido) → agente XenStore exigido pelo CloudStack/XenServer;
* `cloud-init clean` → imagem generalizada: no primeiro boot na interNuvem o
  cloud-init cria o usuário `debian` (sudo sem senha) a partir dos metadados
  do CloudStack, exatamente como nas imagens oficiais do Debian.

## Subindo na interNuvem

Hospede o `.vhd` em algum local acessível e cadastre a imagem por URL.
No template (modelo) da VM:

* ostype: `Other Linux amd64`;
* marcar: `isextractable`, `passwordEnabled`, `requireHvm`;
* **não** marcar `dynamicallyScalable` (a interNuvem ainda não tem esse
  recurso);
* disk offering ≥ 3 GiB (tamanho virtual da imagem); o
  `cloud-initramfs-growroot` expande o filesystem para o disco inteiro no
  primeiro boot.