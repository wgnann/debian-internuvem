#!/bin/bash
# Runs INSIDE the image being built (first boot, via cloud-init runcmd).
# Applies the interNuvem customizations and generalizes the image.
#
# The build script (scripts/build-internuvem-vhd.sh) replaces __DEB_SHA256__
# with the sha256 of the pinned xe-guest-utilities .deb it embeds in the seed.
set -euo pipefail -x
exec > /var/tmp/internuvem-customize.log 2>&1
echo "=== interNuvem customization start $(date -Is) ==="

# 1) xe-guest-utilities: pinned .deb shipped inside the seed as base64
base64 -d /root/xe-guest-utilities.deb.b64 > /root/xe-guest-utilities.deb
echo "__DEB_SHA256__  /root/xe-guest-utilities.deb" | sha256sum -c -
dpkg -i /root/xe-guest-utilities.deb
dpkg -l | grep -i xe-guest || true

# 2) login prompt on the serial console
systemctl enable serial-getty@ttyS0.service
systemctl is-enabled serial-getty@ttyS0.service || true

# 3) regenerate GRUB with the interNuvem serial configuration
#    (/etc/default/grub and /etc/default/grub.d/15_timeout.cfg were written
#    by cloud-init write_files before this script runs)
update-grub

# 4) generalize: wipe cloud-init state so the first boot on interNuvem
#    configures the instance fresh (CloudStack metadata creates the
#    "debian" user with NOPASSWD sudo, per 01_debian_cloud.cfg)
cloud-init clean --logs --seed

# 5) drop the seed payloads (the customization log in /var/tmp stays for
#    the offline verification step)
rm -f /root/xe-guest-utilities.deb.b64 /root/xe-guest-utilities.deb /root/internuvem-customize.sh

echo "=== interNuvem customization done $(date -Is) ==="
