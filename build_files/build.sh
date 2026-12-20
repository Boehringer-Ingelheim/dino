#!/bin/bash

set -ouex pipefail

# Copy the contents of system_files/ of the git repo to /
cp -avf "/ctx/system_files"/. /

# 1. Configuration
TASK_DIR="/ctx/tasks"

echo "--- Starting Task Runner ---"

# 2. Validation
if [ ! -d "$TASK_DIR" ]; then
    echo "Error: Directory '$TASK_DIR' not found."
    exit 1
fi

# The base image's SELinux policy must not be upgraded by a task: the
# selinux-policy-targeted RPM overwrites the file_contexts.subs_dist that
# rpm-ostree adapted for /var/home, which leaves home directories labelled
# default_t (e.g. sshd can't read ~/.ssh/authorized_keys).
policy_before=$(rpm -q selinux-policy selinux-policy-targeted)

# 3. The Execution Loop
# We use a 'for' loop which naturally sorts 01, 02, 03...
for script in "$TASK_DIR"/[0-9]*.sh; do

    # Handle case where no files match the pattern
    [ -e "$script" ] || { echo "No task scripts found."; exit 0; }

    echo "[RUNNING] $(basename "$script")"

    # Run the script.
    # Because 'set -e' is active in THIS script, if the command below
    # returns a non-zero exit code, the runner will stop immediately.
    bash "$script"

    echo "[SUCCESS] $(basename "$script") completed."
    echo "----------------------------"
done

if [ "$(rpm -q selinux-policy selinux-policy-targeted)" != "$policy_before" ]; then
    echo "Error: a task changed the base image's SELinux policy package:" >&2
    echo "$policy_before" >&2
    rpm -q selinux-policy selinux-policy-targeted >&2
    exit 1
fi

echo "All tasks finished successfully."
