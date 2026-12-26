# Verificação da imagem

Como a imagem gerada é verificada: checagens automáticas do pipeline e os
procedimentos manuais usados durante o desenvolvimento (reproduzíveis contra
qualquer VHD).

## 1. Checagens automáticas (todo build)

`scripts/build-internuvem-vhd.sh` encerra com inspeção offline (debugfs na
partição extraída) + boot de prova no console serial. O resultado sai em
`build/verify-<suite>-<arch>.txt` (e `build/boot*.log`).

### Customizações

| Checagem | Esperado |
|---|---|
| `/etc/cloud/ds-identify.cfg` | `datasource: CloudStack` |
| `/etc/default/grub` | `GRUB_TIMEOUT=5`, `GRUB_TERMINAL_OUTPUT="console serial"`, `GRUB_SERIAL_COMMAND="serial --speed=115200"` |
| `/etc/default/grub.d/15_timeout.cfg` | `GRUB_TIMEOUT=5` (a imagem oficial traz `0` nesse arquivo!) |
| `/boot/grub/grub.cfg` | `set timeout=5` no ramo normal; cmdline do kernel com `console=ttyS0,115200` |
| dpkg | `xe-guest-utilities` com *install ok installed* |
| systemd | `serial-getty@ttyS0` habilitado |
| cloud-init | estado limpo (`/var/lib/cloud/sem` vazio); log da customização em-VM presente (sha256 do deb OK + "done") |
| seed | exatamente 5 entradas `write_files` no user-data montado (guard no script) |

### Prontidão XenServer

| Checagem | Esperado |
|---|---|
| config do kernel | `CONFIG_XEN=y`, `CONFIG_XEN_PVHVM_GUEST=y`, `CONFIG_XEN_BALLOON=y`, frontends blk/net |
| módulos | `xen-blkfront`, `xen-netfront`, `xenfs`, `xen-privcmd` |
| initramfs | `xen-blkfront`, `xen-netfront`, `ahci`, `ata_piix`, `virtio_blk` |
| VHD (no host) | rodapé `conectix` (VHD dinâmico válido) |
| INFO (não falha) | contagem de dirs `e1000*` — esperado `0` no kernel cloud (ver seção 3) |

### Boot de prova (console serial)

- menu do GRUB com contagem *"executed automatically in 5s."* no ttyS0;
- cmdline do kernel com `console=ttyS0,115200`;
- prompt de login no console serial.

## 2. Procedimentos manuais (usados no desenvolvimento)

### Extrair a partição do VHD (inspeção offline sem montar)

```bash
qemu-img convert -O raw image_trixie_internuvem_amd64.vhd image.raw

# setor inicial da MAIOR partição. Atenção: o dump GPT do sfdisk tem
# espaços depois de "start=" — daí o [[:space:]]* no regex.
START=$(sfdisk -d image.raw \
  | sed -n 's/^[^:]*: start=[[:space:]]*\([0-9]*\), size=[[:space:]]*\([0-9]*\).*/\1 \2/p' \
  | sort -k2,2n | tail -1 | cut -d' ' -f1)

dd if=image.raw of=p1.img bs=512 skip="$START" status=none
```

### debugfs: inspecionar o filesystem sem montar

```bash
debugfs -R 'cat /etc/cloud/ds-identify.cfg' p1.img
debugfs -R 'ls /boot' p1.img

# versão do kernel a partir do nome do initrd:
KVER=$(debugfs -R 'ls /boot' p1.img | tr -s ' ' '\n' \
       | grep -E '^initrd' | head -1 | sed 's/^initrd.img-//')

debugfs -R "cat /boot/config-$KVER" p1.img | grep -E '^CONFIG_XEN'
debugfs -R "ls /lib/modules/$KVER/kernel/drivers/block" p1.img
```

### initramfs: listar os módulos lá dentro

```bash
debugfs -R "cat /boot/initrd.img-$KVER" p1.img > initrd.bin
( zstdcat || zcat || xzcat ) initrd.bin | cpio -t | grep -E 'xen|ahci|ata_|virtio'
```

(o initramfs do trixie é comprimido com zstd.)

### Rodapé do VHD

```bash
tail -c 512 image_trixie_internuvem_amd64.vhd | head -c 8   # → conectix
```

### Boot de prova (sem seed, só console serial)

```bash
qemu-system-x86_64 -enable-kvm -m 2048 \
  -drive file=image.raw,format=raw,if=ide \
  -display none -serial file:boot.log -no-reboot &
# aguardar o boot (~2 min) e então:
grep -E 'executed automatically|console=ttyS0|login:' boot.log
```

## 3. Achados verificados (2026-12-25 — trixie genericcloud, kernel 6.12.122+deb13-cloud-amd64)

- **Suporte Xen completo no kernel**: `CONFIG_XEN=y`, `CONFIG_XEN_PVHVM=y`,
  `CONFIG_XEN_PVHVM_GUEST=y`, `CONFIG_XEN_BALLOON=y`, `CONFIG_HVC_XEN=y`;
  frontends `xen-blkfront`/`xen-netfront`/`xen-scsifront` =m; módulos
  `xenfs`, `xen-privcmd`, `xen-evtchn`, `xen-gntdev` presentes → o
  **xe-guest-utilities funciona de verdade** (XenStore, ballooning,
  report de IP, shutdown/restart coordenado com CloudStack/XenCenter).
- **Initramfs** contém `xen-blkfront`, `xen-netfront`, `ahci`, `ata_piix`,
  `virtio_blk`, `virtio_net` → o boot funciona tanto com disco apresentado
  de forma emulada (IDE/SATA) quanto PV.
- **Kernel cloud "pão-duro"**: `# CONFIG_E1000 is not set`,
  `# CONFIG_E1000E is not set`, sem rtl8139/rtl8169/igb. Na XenServer isso
  não é problema (o caminho é PVHVM via frontends). **Cuidado em testes
  locais**: no qemu use `virtio-net-pci` — com NIC modelo `e1000` não há rede.
- **Avisos do sfdisk** `GPT PMBR size mismatch` /
  `backup GPT table is not on the end of the device`: mania cosmética das
  imagens oficiais do Debian (geometria de 3 GiB); a GPT primária está
  íntegra e o boot foi comprovado. Não deixe ferramenta de partição
  "corrigir"/reescrever a tabela.
- **VHD**: dinâmico, 3 GiB virtuais, rodapé `conectix` ✓.