#!/bin/bash

set -ouex pipefail

# Install the Himmelblau packages from the local repository built from source
# in the Containerfile's himmelblau stage. Its priority makes it win over any
# other repository shipping the same package names.
dnf install -y \
    --repofrompath=himmelblau-src,/ctx/himmelblau-rpms \
    --setopt=himmelblau-src.gpgcheck=0 \
    --setopt=himmelblau-src.priority=1 \
    --setopt=himmelblau-src.metadata_expire=0 \
    himmelblau pam-himmelblau nss-himmelblau himmelblau-sso himmelblau-selinux

# The dispatcher and its logon actions are invoked by himmelblaud-tasks as root,
# after USERNAME has been resolved by Himmelblau.
chmod 0755 /usr/bin/himmelblau-logon /usr/libexec/himmelblau/logon.d/*

# Configuring PAM for Himmelblau
aad-tool configure-pam

# Enable Himmelblau services
systemctl enable himmelblaud himmelblaud-tasks himmelblau-hsm-pin-init

# Authselect profile setup to keep systemd-sysusers functional in the image build process
authselect list
authselect select himmelblau with-altfiles --force
authselect apply-changes

# Do any configuration that expects a live system
systemctl enable himmelblau-on-boot.service
