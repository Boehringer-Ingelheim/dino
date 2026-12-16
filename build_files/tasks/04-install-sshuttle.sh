#!/usr/bin/bash

set -ouex pipefail

# Install sshuttle
dnf5 install -y sshuttle

# Discover exact installed site-packages directory for reproducible least-privilege sudoers.
SSHUTTLE_PYTHONPATH="$(python3 -c 'import os, sshuttle; print(os.path.dirname(os.path.dirname(sshuttle.__file__)))')"
SSHUTTLE_PYTHONPATH_RE="${SSHUTTLE_PYTHONPATH//./\\.}"

# Preconfigure least-privilege passwordless sudoers (%wheel):
# - Only sshuttle's internal --firewall helper (never arbitrary sshuttle args like -e/--ssh-cmd)
# - Only the scoped ts-dns0 split-DNS helper with validated up/down syntax
install -d -m 0750 -o root -g root /etc/sudoers.d
cat > /etc/sudoers.d/sshuttle <<EOF
Cmnd_Alias SSHUTTLE = \\
  /usr/bin/env ^PYTHONPATH=${SSHUTTLE_PYTHONPATH_RE} /usr/bin/sshuttle (-v )*--method (auto|nft|nat|tproxy) --firewall( --syslog)?\$, \\
  /usr/bin/sshuttle ^(-v )*--method (auto|nft|nat|tproxy) --firewall( --syslog)?\$, \\
  /usr/share/ublue-os/just/scripts/teamspace-split-dns.sh ^up [0-9]{1,3}(\\.[0-9]{1,3}){3}( [A-Za-z0-9.*~-]+)+\$, \\
  /usr/share/ublue-os/just/scripts/teamspace-split-dns.sh ^down\$

%wheel ALL=NOPASSWD: SSHUTTLE
EOF

chown root:root /etc/sudoers.d/sshuttle
chmod 0440 /etc/sudoers.d/sshuttle
visudo -cf /etc/sudoers.d/sshuttle
