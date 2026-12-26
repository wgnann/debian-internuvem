#!/bin/bash
# Builds the Debian cloud image for USP's interNuvem (Apache CloudStack 4.11
# on XenServer) by CUSTOMIZING the official Debian "genericcloud" image --
# no FAI, no debootstrap, no root on the build host.
#
# Pipeline (VM work runs inside Apptainer; KVM when available, TCG otherwise):
#   1. downloads the latest official genericcloud qcow2 (SHA512-verified),
#   2. fetches the pinned xe-guest-utilities .deb (scripts/fetch-xe-guest-utilities.sh),
#   3. builds a one-time Apptainer SIF with the qemu toolchain (container/qemu-tools.def),
#   4. assembles a NoCloud seed ISO from seed/ + the .deb (inlined, sha256-checked),
#   5. boots the image in qemu: cloud-init applies the customizations, cleans
#      its state and powers the VM off by itself,
#   6. converts the result to a dynamic VHD for CloudStack,
#   7. verifies the result offline (debugfs: customizations + XenServer
#      readiness) and boots it once more to prove the serial console
#      end-to-end (skip with --no-boot-test).
#      Verification details: docs/verificacao.md
#
# Customizations applied (sources in seed/):
#   * /etc/cloud/ds-identify.cfg         -> "datasource: CloudStack"
#   * /etc/default/grub                  -> serial console config (seed/grub)
#   * /etc/default/grub.d/15_timeout.cfg -> GRUB_TIMEOUT=5 (image default is 0!)
#   * serial-getty@ttyS0 enabled         -> login prompt on the serial console
#   * xe-guest-utilities (pinned .deb)   -> XenStore agent for CloudStack
#   * cloud-init clean                   -> image stays generalized; the first
#     boot on interNuvem creates the "debian" user (NOPASSWD sudo) from the
#     CloudStack metadata, exactly like the official Debian cloud images.
#
# Usage:
#   ./scripts/build-internuvem-vhd.sh [options]
#
# Options:
#   --dist DIST       Debian suite to download (default: trixie)
#   --arch ARCH       architecture (default: amd64)
#   --workdir DIR     artifacts directory (default: build)
#   --no-boot-test    skip the second boot (serial console proof)
#   --keep-work       keep intermediate files (raw images, seed.iso, ...)
#   -h, --help        show this help
#
# Output: <workdir>/image_<dist>_internuvem_<arch>.vhd
#         <workdir>/verify-<dist>-<arch>.txt, boot1/boot2 logs, build.log
#
# Host requirements: bash, curl, sed, grep, base64, coreutils (sha256sum,
# sha512sum, dd), apptainer. KVM access (/dev/kvm) strongly recommended;
# without it the build still works via TCG emulation (much slower).
# The one-time SIF build needs unprivileged user namespaces or fakeroot.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

DIST="trixie"
ARCH="amd64"
WORKDIR="build"
BOOT_TEST=1
KEEP_WORK=0

while [ $# -gt 0 ]; do
    case "$1" in
        --dist)         DIST="$2"; shift ;;
        --arch)         ARCH="$2"; shift ;;
        --workdir)      WORKDIR="$2"; shift ;;
        --no-boot-test) BOOT_TEST=0 ;;
        --keep-work)    KEEP_WORK=1 ;;
        -h|--help)      sed -n '2,/^set -euo pipefail/{/^set -euo pipefail/!p;}' "$0"; exit 0 ;;
        *)              echo "error: unknown option: $1 (see --help)" >&2; exit 1 ;;
    esac
    shift
done

# --- 0. host checks ------------------------------------------------------------
missing=0
for cmd in apptainer curl sed grep base64 sha256sum sha512sum dd python3; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "missing required command: $cmd" >&2; missing=1; }
done
[ "$missing" -eq 0 ] || { echo "install the missing commands first (python3 is only used for a soft YAML check)" >&2; exit 1; }

for f in container/qemu-tools.def seed/grub seed/ds-identify.cfg seed/15_timeout.cfg seed/customize.sh scripts/fetch-xe-guest-utilities.sh; do
    [ -f "$f" ] || { echo "error: required file not found: $f" >&2; exit 1; }
done

if (exec 9<>/dev/kvm) 2>/dev/null; then
    KVMOPT="-enable-kvm -cpu host"
else
    KVMOPT="-accel tcg"
    echo "WARNING: /dev/kvm not accessible -- building via TCG emulation (SLOW)." >&2
fi

mkdir -p "$WORKDIR"
WORKDIR_ABS="$(cd "$WORKDIR" && pwd)"
SIF="$WORKDIR/qemu-tools.sif"

# --- 1. xe-guest-utilities .deb -------------------------------------------------
if ! ls localdebs/xe-guest-utilities*_amd64.deb >/dev/null 2>&1; then
    echo "==> fetching xe-guest-utilities .deb ..."
    ./scripts/fetch-xe-guest-utilities.sh
fi
DEB="$(find localdebs -maxdepth 1 -name 'xe-guest-utilities*_amd64.deb' -print -quit)"
DEB_SHA="$(sha256sum "$DEB" | cut -d' ' -f1)"
echo "==> using $DEB (sha256 $DEB_SHA)"

# --- 2. Apptainer SIF (one-time) --------------------------------------------------
if [ ! -f "$SIF" ] || [ container/qemu-tools.def -nt "$SIF" ]; then
    echo "==> building Apptainer SIF from container/qemu-tools.def (~2 min) ..."
    apptainer build --force "$SIF" container/qemu-tools.def
fi

# --- 3. download the official genericcloud image ----------------------------------
URL_BASE="https://cloud.debian.org/images/cloud/$DIST/latest"
echo "==> finding the genericcloud qcow2 for $DIST/$ARCH at $URL_BASE/"
listing="$(curl -fsSL "$URL_BASE/")"
img_name="$(printf '%s\n' "$listing" | grep -oE "debian-[A-Za-z0-9._-]+-genericcloud-${ARCH}\.qcow2" | head -1 || true)"
[ -n "$img_name" ] || { echo "error: no genericcloud qcow2 found for $DIST/$ARCH" >&2; exit 1; }
echo "    image: $img_name"

if [ ! -f "$WORKDIR/$img_name" ] || [ ! -f "$WORKDIR/SHA512SUMS" ]; then
    echo "==> downloading $img_name (~340 MB) ..."
    curl -fL --retry 3 -sS -o "$WORKDIR/$img_name" "$URL_BASE/$img_name"
    curl -fsSL -o "$WORKDIR/SHA512SUMS" "$URL_BASE/SHA512SUMS"
fi
echo "==> verifying SHA512 ..."
( cd "$WORKDIR" && grep -F "  $img_name" SHA512SUMS | sha512sum -c - )

# --- 4. assemble the NoCloud seed (on the host; genisoimage runs in the SIF) ------
echo "==> assembling NoCloud seed from seed/ + $DEB"
{
    cat <<'EOF'
#cloud-config
hostname: internuvem-build
preserve_hostname: false

write_files:
EOF
    emit() { # $1=path $2=permissions $3=file
        printf '  - path: %s\n' "$1"
        printf "    permissions: '%s'\n" "$2"
        printf '    content: |\n'
        # awk (not sed) so the output ALWAYS ends with a newline: a seed file
        # without trailing newline would otherwise get its last content line
        # merged into the next YAML key below.
        awk '{print "      " $0}' "$3"
    }
    emit /etc/cloud/ds-identify.cfg        0644 seed/ds-identify.cfg
    emit /etc/default/grub                 0644 seed/grub
    emit /etc/default/grub.d/15_timeout.cfg 0644 seed/15_timeout.cfg
    printf '  - path: /root/xe-guest-utilities.deb.b64\n'
    printf "    permissions: '%s'\n" "0600"
    printf '    content: |\n'
    base64 "$DEB" | awk '{print "      " $0}'
    printf '  - path: /root/internuvem-customize.sh\n'
    printf "    permissions: '%s'\n" "0755"
    printf '    content: |\n'
    sed -e "s/__DEB_SHA256__/${DEB_SHA}/" seed/customize.sh | awk '{print "      " $0}'
    cat <<EOF

runcmd:
  - /root/internuvem-customize.sh

power_state:
  mode: poweroff
  message: interNuvem customization complete - powering off
EOF
} > "$WORKDIR/user-data"

printf 'instance-id: internuvem-%s\nlocal-hostname: internuvem-build\n' "$(date +%s)" > "$WORKDIR/meta-data"
printf 'version: 2\nethernets:\n  all:\n    match:\n      name: "e*"\n    dhcp4: true\n' > "$WORKDIR/network-config"

if python3 -c 'import yaml' 2>/dev/null; then
    if python3 -c 'import yaml, sys; yaml.safe_load(open(sys.argv[1]))' "$WORKDIR/user-data"; then
        echo "    user-data YAML: valid"
    else
        echo "error: assembled user-data is not valid YAML" >&2
        exit 1
    fi
fi

# Sanity: the emitter must produce exactly the 5 expected write_files entries.
# (PyYAML silently accepts duplicate keys, so the YAML check above alone would
# not catch a merged-line bug -- this count would have.)
n_files=$(grep -c '^  - path: ' "$WORKDIR/user-data" || true)
if [ "$n_files" -ne 5 ]; then
    echo "error: assembled user-data has $n_files write_files entries (expected 5)" >&2
    exit 1
fi

# --- 5. generate + run the in-container pipeline -----------------------------------
cat > "$WORKDIR/build-env.sh" <<EOF
# shellcheck shell=bash
# shellcheck disable=SC2034  # vars are consumed by pipeline-in-container.sh (sourced)
DIST='$DIST'
ARCH='$ARCH'
IMG_NAME='$img_name'
VHD_NAME='image_${DIST}_internuvem_${ARCH}.vhd'
BOOT_TEST=$BOOT_TEST
KEEP_WORK=$KEEP_WORK
KVMOPT='$KVMOPT'
BOOT1_TIMEOUT=1800
BOOT2_TIMEOUT=420
EOF

cat > "$WORKDIR/pipeline-in-container.sh" <<'PIPELINE'
#!/bin/bash
# Generated by scripts/build-internuvem-vhd.sh -- runs INSIDE the Apptainer SIF.
set -u
cd /work || exit 1
. /work/build-env.sh

TMP=/work/tmp
mkdir -p "$TMP"
fail=0

dcat() { debugfs -R "cat $1" "$2" 2>/dev/null; }

echo "== [1/5] seed ISO =="
genisoimage -V cidata -J -r -o seed.iso meta-data user-data network-config \
    || { echo "FAIL: genisoimage"; exit 1; }
ls -la seed.iso

echo "== [2/5] boot #1: apply customizations (VM powers itself off) =="
cp "/work/$IMG_NAME" "$TMP/working.qcow2"
# shellcheck disable=SC2086  # KVMOPT: word splitting is intentional (multiple qemu options)
timeout "$BOOT1_TIMEOUT" qemu-system-x86_64 $KVMOPT -m 2048 \
    -drive "file=$TMP/working.qcow2,format=qcow2,if=ide" \
    -cdrom seed.iso \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -display none -serial "file:$TMP/boot1.log" -monitor none -no-reboot
rc=$?
echo "    boot1 exit code: $rc (0 = guest powered itself off)"
cp "$TMP/boot1.log" "/work/boot1-$DIST-$ARCH.log" 2>/dev/null || true
if [ "$rc" -ne 0 ]; then
    echo "  FAIL: boot1 did not complete (rc=$rc)"
    tail -30 "$TMP/boot1.log" 2>/dev/null
    fail=1
fi

echo "== [3/5] convert to VHD =="
qemu-img convert -O vpc "$TMP/working.qcow2" "/work/$VHD_NAME" || { echo "FAIL: qemu-img convert"; exit 1; }
qemu-img info "/work/$VHD_NAME" | sed 's/^/    /'

echo "== [4/5] offline verification (debugfs) =="
VERIFY="/work/verify-$DIST-$ARCH.txt"
qemu-img convert -O raw "$TMP/working.qcow2" "$TMP/final.raw"
START="$(sfdisk -d "$TMP/final.raw" 2>/dev/null \
    | sed -n 's/^[^:]*: start=[[:space:]]*\([0-9]*\), size=[[:space:]]*\([0-9]*\).*/\1 \2/p' \
    | sort -k2,2n | tail -1 | cut -d' ' -f1)"
echo "    root partition start sector: $START"
{
    if [ -z "$START" ]; then
        echo "  FAIL: could not determine the root partition start sector"
        fail=1
    else
        P1="$TMP/final-p1.img"
        dd if="$TMP/final.raw" of="$P1" bs=512 skip="$START" status=none

        check_eq() { # desc expected actual
            if [ "$2" = "$3" ]; then echo "  OK:   $1"
            else echo "  FAIL: $1 (expected '$2', got '$3')"; fail=1; fi
        }
        check_has() { # desc content pattern
            if printf '%s\n' "$2" | grep -qF -- "$3"; then echo "  OK:   $1"
            else echo "  FAIL: $1 (missing: '$3')"; fail=1; fi
        }

        check_eq "ds-identify.cfg" "datasource: CloudStack" "$(dcat /etc/cloud/ds-identify.cfg "$P1")"
        check_eq "grub.d/15_timeout.cfg" "GRUB_TIMEOUT=5" "$(dcat /etc/default/grub.d/15_timeout.cfg "$P1")"

        g="$(dcat /etc/default/grub "$P1")"
        check_has "/etc/default/grub: GRUB_TIMEOUT=5"        "$g" "GRUB_TIMEOUT=5"
        check_has '/etc/default/grub: terminal output'       "$g" 'GRUB_TERMINAL_OUTPUT="console serial"'
        check_has '/etc/default/grub: serial command'        "$g" 'GRUB_SERIAL_COMMAND="serial --speed=115200"'

        gr="$(dcat /boot/grub/grub.cfg "$P1")"
        tb="$(printf '%s\n' "$gr" | grep -A9 'recordfail' | head -12)"
        if printf '%s\n' "$tb" | grep -q 'set timeout=5'; then
            echo "  OK:   grub.cfg normal-branch timeout = 5"
        else
            echo "  FAIL: grub.cfg timeout block:"; printf '%s\n' "$tb"; fail=1
        fi
        kl="$(printf '%s\n' "$gr" | grep -m1 'linux.*/vmlinuz')"
        check_has "grub.cfg kernel cmdline: console=ttyS0,115200" "$kl" "console=ttyS0,115200"

        dx="$(dcat /var/lib/dpkg/status "$P1" | grep -A1 '^Package: xe-guest-utilities')"
        check_has "xe-guest-utilities: install ok installed" "$dx" "install ok installed"

        wants="$(debugfs -R 'ls /etc/systemd/system/getty.target.wants' "$P1" 2>/dev/null)"
        check_has "serial-getty@ttyS0 enabled" "$wants" "serial-getty@ttyS0"

        clog="$(dcat /var/tmp/internuvem-customize.log "$P1")"
        check_has "in-VM customization log: sha256 OK"  "$clog" ": OK"
        check_has "in-VM customization log: done"       "$clog" "customization done"

        sem="$(debugfs -R 'ls /var/lib/cloud/sem' "$P1" 2>/dev/null)"
        if [ -z "$sem" ]; then echo "  OK:   cloud-init state cleaned"
        else echo "  WARN: /var/lib/cloud/sem not empty after clean"; fi

        echo
        echo "-- XenServer readiness --"
        INITRD="$(debugfs -R 'ls /boot' "$P1" 2>/dev/null | tr -s ' ' '\n' | grep -E '^initrd' | head -1)"
        KVER="${INITRD#initrd.img-}"
        if [ -z "$INITRD" ] || [ "$KVER" = "$INITRD" ]; then
            echo "  FAIL: could not find the initrd / kernel version in /boot"
            fail=1
        else
            echo "  kernel: $KVER"
            cfg="$(debugfs -R "cat /boot/config-$KVER" "$P1" 2>/dev/null)"
            check_has "config: CONFIG_XEN=y"               "$cfg" "CONFIG_XEN=y"
            check_has "config: CONFIG_XEN_PVHVM_GUEST=y"   "$cfg" "CONFIG_XEN_PVHVM_GUEST=y"
            check_has "config: CONFIG_XEN_BALLOON=y"       "$cfg" "CONFIG_XEN_BALLOON=y"
            check_has "config: CONFIG_XEN_BLKDEV_FRONTEND" "$cfg" "CONFIG_XEN_BLKDEV_FRONTEND="
            check_has "config: CONFIG_XEN_NETDEV_FRONTEND" "$cfg" "CONFIG_XEN_NETDEV_FRONTEND="

            modblk="$(debugfs -R "ls /lib/modules/$KVER/kernel/drivers/block" "$P1" 2>/dev/null | tr -s ' ' '\n')"
            modnet="$(debugfs -R "ls /lib/modules/$KVER/kernel/drivers/net" "$P1" 2>/dev/null | tr -s ' ' '\n')"
            modxen="$(debugfs -R "ls /lib/modules/$KVER/kernel/drivers/xen" "$P1" 2>/dev/null | tr -s ' ' '\n')"
            check_has "module: xen-blkfront (PV disk)"   "$modblk" "xen-blkfront"
            check_has "module: xen-netfront (PV net)"   "$modnet" "xen-netfront"
            check_has "module: xenfs (XenStore access)" "$modxen" "xenfs"
            check_has "module: xen-privcmd"             "$modxen" "xen-privcmd"

            # Informational: the Debian "cloud" kernel is trimmed (no e1000/
            # rtl8139); on XenServer the PV frontends above are used anyway.
            nic="$(debugfs -R "ls /lib/modules/$KVER/kernel/drivers/net/ethernet/intel" "$P1" 2>/dev/null | tr -s ' ' '\n' | grep -c '^e1000' || true)"
            echo "  INFO:   e1000* dirs under drivers/net/ethernet/intel: $nic (0 = expected on cloud kernels; XenServer uses the PV frontends; in qemu tests use virtio-net)"

            # initramfs contents (needs cpio + a decompressor inside the SIF)
            if command -v cpio >/dev/null 2>&1; then
                debugfs -R "cat /boot/$INITRD" "$P1" > "$TMP/initrd.bin"
                ilist="$TMP/initrd-list.txt"
                : > "$ilist"
                for dec in zstdcat zcat xzcat; do
                    command -v "$dec" >/dev/null 2>&1 || continue
                    "$dec" "$TMP/initrd.bin" 2>/dev/null | cpio -t > "$ilist" 2>/dev/null
                    [ -s "$ilist" ] && break
                done
                if [ -s "$ilist" ]; then
                    for m in xen-blkfront xen-netfront ahci ata_piix virtio_blk; do
                        if grep -qm1 -- "$m" "$ilist"; then
                            echo "  OK:   initramfs: $m"
                        else
                            echo "  FAIL: initramfs: $m missing"
                            fail=1
                        fi
                    done
                else
                    echo "  WARN: could not list the initramfs (compression not recognized?)"
                fi
                rm -f "$TMP/initrd.bin" "$ilist"
            else
                echo "  WARN: cpio not available inside the SIF -- initramfs not checked (rebuild the SIF on the host: rm build/qemu-tools.sif and re-run)"
            fi
        fi

        rm -f "$P1"
    fi
} > "$VERIFY" 2>&1
cat "$VERIFY"

echo "== [5/5] boot #2: serial console proof =="
if [ "$BOOT_TEST" -eq 1 ]; then
    # shellcheck disable=SC2086  # KVMOPT: word splitting is intentional (multiple qemu options)
    timeout "$BOOT2_TIMEOUT" qemu-system-x86_64 $KVMOPT -m 2048 \
        -drive "file=$TMP/working.qcow2,format=qcow2,if=ide" \
        -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
        -display none -serial "file:$TMP/boot2.log" -monitor none -no-reboot
    rc=$?
    echo "    boot2 exit code: $rc (124 = expected, image keeps running)"
    cp "$TMP/boot2.log" "/work/boot2-$DIST-$ARCH.log" 2>/dev/null || true
    {
        if grep -qF 'executed automatically in 5s.' "$TMP/boot2.log" 2>/dev/null; then
            echo "  OK:   GRUB menu countdown 5s on serial (GRUB_TIMEOUT=5 in effect)"
        else
            echo "  FAIL: no 'executed automatically in 5s.' countdown in boot2.log"
            fail=1
        fi
        if grep -qF 'console=ttyS0,115200' "$TMP/boot2.log" 2>/dev/null; then
            echo "  OK:   kernel booted with console=ttyS0,115200"
        else
            echo "  FAIL: kernel cmdline without console=ttyS0,115200"
            fail=1
        fi
        if grep -q 'login:' "$TMP/boot2.log" 2>/dev/null; then
            echo "  OK:   login prompt appeared on the serial console"
        else
            echo "  FAIL: no login prompt on serial (see boot2 log)"
            fail=1
        fi
    } >> "$VERIFY" 2>&1
    tail -12 "$VERIFY"
else
    echo "    (--no-boot-test: skipped)"
fi

echo "== cleanup =="
if [ "$KEEP_WORK" -eq 1 ]; then
    echo "    --keep-work: $TMP kept"
else
    rm -rf "$TMP"
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "RESULT: ALL CHECKS PASSED"
else
    echo "RESULT: SOME CHECKS FAILED -- inspect $VERIFY"
fi
exit "$fail"
PIPELINE

echo "==> running the pipeline inside Apptainer (log: $WORKDIR/build.log) ..."
set +e
apptainer exec --bind "$WORKDIR_ABS:/work" "$SIF" bash /work/pipeline-in-container.sh 2>&1 | tee "$WORKDIR/build.log"
rc="${PIPESTATUS[0]}"
set -e

# --- 6. final report ----------------------------------------------------------------
VHD="$WORKDIR/image_${DIST}_internuvem_${ARCH}.vhd"
echo
if [ "$rc" -ne 0 ] || [ ! -f "$VHD" ]; then
    echo "error: build failed (pipeline rc=$rc)" >&2
    exit 1
fi
# VHD sanity: the fixed-size footer at the end of the file must start with "conectix"
footer="$(tail -c 512 "$VHD" | head -c 8)"
if [ "$footer" != "conectix" ]; then
    echo "error: $VHD is not a VHD (footer '$footer' != 'conectix')" >&2
    exit 1
fi
echo "==> VHD footer 'conectix': OK"
echo "==> Done."
ls -lh "$VHD"
sha256sum "$VHD"
cat <<'EOF'

Next step - upload to interNuvem (host the file somewhere reachable and
register it as an image via URL), then create the template with:
  * OS type:        Other Linux (64-bit)  /  Other Linux amd64
  * isextractable:  yes
  * passwordEnabled: yes
  * requireHvm:     yes   (XenServer PVHVM/HVM guest)
  * dynamicallyScalable: no  (interNuvem does not offer this yet)
  * disk offering:  >= the image virtual size (3 GiB); cloud-initramfs-growroot
                    expands the filesystem to the whole disk on first boot.

Inside the VM, cloud-init uses the CloudStack datasource (metadata service
at 169.254.169.254); the first boot creates the user "debian" (sudo, no
password) and the serial console (ttyS0, 115200) shows a login prompt.
EOF
exit "$rc"