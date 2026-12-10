# Building and testing an installer ISO locally

This guide builds the installer with GitHub Actions, downloads it, and tests an
installation in a local QEMU/KVM virtual machine on Fedora. The ISO installs
`dino:stable` by default; pass `-f image_tag=latest` (or a `feat-*`/`fix-*`
tag) to test another stream. The installed system keeps tracking the tag the
ISO was built from.

## Prerequisites

Install the required tools:

```bash
sudo dnf install gh qemu-img qemu-system-x86-core qemu-ui-gtk edk2-ovmf swtpm
```

Authenticate the GitHub CLI and check that KVM is available:

```bash
gh auth status
test -r /dev/kvm && test -w /dev/kvm && echo "KVM access is ready"
```

QEMU should run as the normal user, not with `sudo`.

## Build the ISO with GitHub Actions

Make sure local `main` matches the latest remote commit:

```bash
git fetch origin main
git rev-list --left-right --count main...origin/main
```

The expected result is `0  0`. Trigger the amd64 disk-image workflow:

```bash
gh workflow run build-disk.yml \
  --repo Boehringer-Ingelheim/dino \
  --ref main \
  -f platform=amd64 \
  -f image_tag=stable \
  -f upload-to-s3=false
```

Find the newly dispatched run and wait for it:

```bash
RUN_ID="$(
  gh run list \
    --repo Boehringer-Ingelheim/dino \
    --workflow build-disk.yml \
    --event workflow_dispatch \
    --limit 1 \
    --json databaseId \
    --jq '.[0].databaseId'
)"

gh run watch "$RUN_ID" \
  --repo Boehringer-Ingelheim/dino \
  --exit-status \
  --interval 30
```

### Installer package repositories (workaround)

bootc-image-builder builds the Anaconda installer environment from RPMs,
so it needs package repositories for the image's distribution. It looks
them up by the image's os-release `ID-VERSION_ID` (`aurora-45`) and ignores
`ID_LIKE=fedora`, which fails with:

```text
error: cannot build manifest: requested repository not found: for distribution "aurora-45"
```

Older bootc-image-builder builds took the repositories from the image
instead, but Aurora ships them disabled, so depsolving fails with
`missing packages: selinux-policy-targeted, coreutils, ...`. Pinning an
older `BIB_IMAGE` therefore does not help.

Until upstream is fixed ([osbuild/image-builder#2866](https://github.com/osbuild/image-builder/issues/2866)),
`build-disk.yml` reads `VERSION_ID` from the image and passes Fedora's
`releases` and `updates` repositories via `--force-repo` for the
`anaconda-iso` build only. These repositories are only used for the
installer environment; the installed system is still the DINO image.
`--force-repo` disables GPG checks for them (they are fetched over HTTPS
from `dl.fedoraproject.org`).

`just build-iso` does not apply this workaround. To build locally, add the
same flags to the bootc-image-builder call, e.g. for Fedora 45 on x86_64:

```bash
--force-repo https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Everything/x86_64/os/ \
--force-repo https://dl.fedoraproject.org/pub/fedora/linux/updates/45/Everything/x86_64/
```

Once the upstream issue is fixed, remove the `bib_args` block from
`build-disk.yml` and this section.

### Fedora-based bootc-image-builder

Because the image's distribution is not recognised, bootc-image-builder
installs the installer packages with its own `rpm`. The CentOS Stream 10
build (`quay.io/centos-bootc/bootc-image-builder`, rpm 4.19) cannot read
Fedora 45 packages and fails in the `org.osbuild.rpm` stage with:

```text
error: error reading from file sha256:...
```

`BIB_IMAGE` in `image-template.env` therefore points at the Fedora-based
build, `ghcr.io/osbuild/bootc-image-builder` (same upstream project and
CLI, newer `rpm`). It is used by `build-disk.yml`, `just build-qcow2`/
`build-iso` and the smoke test.

## Download the ISO

Each matrix job uploads its own artifact, named
`dino-<tag>-<disk type>-<platform>`:

```bash
mkdir -p output/main-iso

gh run download "$RUN_ID" \
  --repo Boehringer-Ingelheim/dino \
  --name dino-stable-anaconda-iso-amd64 \
  --dir output/main-iso

ISO="$(find "$PWD/output/main-iso" -type f -name '*.iso' -print -quit)"
test -n "$ISO" || { echo "ISO not found"; exit 1; }
ISO="$(realpath "$ISO")"
echo "$ISO"
(cd output/main-iso && sha256sum -c SHA256SUMS)
```

The Actions artifact is several gigabytes, so the download can take some time.

## Prepare the VM

Create a 64 GiB sparse QCOW2 disk, a writable copy of the UEFI variable store,
and persistent TPM state:

```bash
mkdir -p "$HOME/vm-disks/dino-test"
mkdir -p "$HOME/vm-disks/dino-test/tpm"

qemu-img create \
  -f qcow2 \
  "$HOME/vm-disks/dino-test/system.qcow2" \
  64G

cp /usr/share/edk2/ovmf/OVMF_VARS.fd \
  "$HOME/vm-disks/dino-test/OVMF_VARS.fd"
```

DINO configures Himmelblau with `hsm_type = tpm`, so the VM must have a TPM
2.0 device. Start the software TPM before each QEMU launch:

```bash
rm -f "$HOME/vm-disks/dino-test/tpm/swtpm.sock"

swtpm socket \
  --tpm2 \
  --tpmstate dir="$HOME/vm-disks/dino-test/tpm" \
  --ctrl type=unixio,path="$HOME/vm-disks/dino-test/tpm/swtpm.sock" \
  --terminate \
  --daemon
```

## Run the installer

Run this from the same shell in which `ISO` was set:

```bash
qemu-system-x86_64 \
  -name dino-installer \
  -machine q35,accel=kvm \
  -cpu host \
  -smp 8 \
  -m 8192 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd \
  -drive if=pflash,format=raw,file="$HOME/vm-disks/dino-test/OVMF_VARS.fd" \
  -drive file="$HOME/vm-disks/dino-test/system.qcow2",if=virtio,format=qcow2,cache=none,discard=unmap \
  -drive file="$ISO",media=cdrom,readonly=on \
  -chardev socket,id=chrtpm,path="$HOME/vm-disks/dino-test/tpm/swtpm.sock" \
  -tpmdev emulator,id=tpm0,chardev=chrtpm \
  -device tpm-crb,tpmdev=tpm0 \
  -boot once=d,menu=on \
  -device virtio-vga \
  -display gtk \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -usb \
  -device usb-tablet
```

`-boot once=d` boots the installer ISO first and prefers the installed disk
after reboot. Press `Ctrl+Alt+G` to release the mouse pointer.

## Boot the installed system

If the VM returns to the installer, close it and restart without attaching the
ISO. Start `swtpm` again first because `--terminate` stops it when QEMU exits:

```bash
rm -f "$HOME/vm-disks/dino-test/tpm/swtpm.sock"

swtpm socket \
  --tpm2 \
  --tpmstate dir="$HOME/vm-disks/dino-test/tpm" \
  --ctrl type=unixio,path="$HOME/vm-disks/dino-test/tpm/swtpm.sock" \
  --terminate \
  --daemon
```

Then boot the installed disk:

```bash
qemu-system-x86_64 \
  -name dino-installed \
  -machine q35,accel=kvm \
  -cpu host \
  -smp 8 \
  -m 8192 \
  -drive if=pflash,format=raw,readonly=on,file=/usr/share/edk2/ovmf/OVMF_CODE.fd \
  -drive if=pflash,format=raw,file="$HOME/vm-disks/dino-test/OVMF_VARS.fd" \
  -drive file="$HOME/vm-disks/dino-test/system.qcow2",if=virtio,format=qcow2,cache=none,discard=unmap \
  -chardev socket,id=chrtpm,path="$HOME/vm-disks/dino-test/tpm/swtpm.sock" \
  -tpmdev emulator,id=tpm0,chardev=chrtpm \
  -device tpm-crb,tpmdev=tpm0 \
  -device virtio-vga \
  -display gtk \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -usb \
  -device usb-tablet
```

The network configuration provides outbound connectivity and forwards host TCP
port `2222` to guest SSH port `22` if SSH is enabled. The installer locks the
root account and does not create a conventional local user; the installed
system is intended to authenticate through Himmelblau.

If GDM reports `Himmelblau authentication service did not become available in
time`, first confirm that the VM was started with the TPM arguments above. The
image requires a TPM and does not fall back to software key storage. From a
guest console with administrative access, inspect the failure with:

```bash
systemctl status himmelblau-hsm-pin-init himmelblaud himmelblaud-tasks
journalctl -b -u himmelblau-hsm-pin-init -u himmelblaud -u himmelblaud-tasks
ls -l /dev/tpm*
```

To repeat the installation from a blank disk:

```bash
rm "$HOME/vm-disks/dino-test/system.qcow2"
rm -rf "$HOME/vm-disks/dino-test/tpm"
mkdir -p "$HOME/vm-disks/dino-test/tpm"
qemu-img create -f qcow2 "$HOME/vm-disks/dino-test/system.qcow2" 64G
```
