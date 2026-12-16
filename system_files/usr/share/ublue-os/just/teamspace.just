# Manage Teamspace AWS profiles & SSH config (interactive or parameterized)
[group('BI helpers')]
[positional-arguments]
teamspace-manage *args:
    #!/usr/bin/bash
    exec /usr/share/ublue-os/just/scripts/manage-teamspace-config.sh "$@"

# Connect to a Teamspace EC2 instance via SSH over SSM (interactive or parameterized)
[group('BI helpers')]
[positional-arguments]
teamspace-connect *args:
    #!/usr/bin/bash
    exec /usr/share/ublue-os/just/scripts/teamspace-connect-ssh.sh "$@"

# Forward a port through a Teamspace EC2 instance via SSM (interactive or parameterized)
[group('BI helpers')]
[positional-arguments]
teamspace-tunnel *args:
    #!/usr/bin/bash
    exec /usr/share/ublue-os/just/scripts/teamspace-tunnel.sh "$@"

# Start an sshuttle VPN tunnel through a Teamspace EC2 instance with split-DNS
[group('BI helpers')]
[positional-arguments]
teamspace-sshuttle *args:
    #!/usr/bin/bash
    exec /usr/share/ublue-os/just/scripts/teamspace-sshuttle.sh "$@"
