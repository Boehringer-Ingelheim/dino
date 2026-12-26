# DINO *(DINO is not OBIC)*

<img src="docs/img/dino.svg" alt="DINO Logo" width="200" align="right"/>

[![DINO Build](https://github.com/boehringer-ingelheim/dino/actions/workflows/build.yml/badge.svg)](https://github.com/boehringer-ingelheim/dino/actions/workflows/build.yml)
[![OSSF-Scorecard Score](https://img.shields.io/ossf-scorecard/github.com/Boehringer-Ingelheim/dino)](https://scorecard.dev/viewer/?uri=github.com%2FBoehringer-Ingelheim%2Fdino)
[![License](https://img.shields.io/github/license/Boehringer-Ingelheim/dino)](LICENSE)

DINO is a custom [bootc](https://github.com/bootc-dev/bootc) image built on top of [`ghcr.io/ublue-os/aurora-dx`](https://github.com/ublue-os/aurora-dx), customized and published for boehringer-ingelheim. It's built with the [Universal Blue](https://universal-blue.org/) image tooling (Containerfile + Just + GitHub Actions).

## Image Streams

The image is built from a single Containerfile on the digest-pinned `ghcr.io/ublue-os/aurora-dx:stable` base. `stable` is not built at all: it is a `latest` image that has run for at least two weeks, promoted unchanged.

| Tag | Comes from | Retention | Purpose |
| --- | --- | --- | --- |
| `latest` | builds of `main` | 28 days, at least 2 images | Integration testing |
| `stable` | promoted `latest` image, weekly | 28 days, at least 2 images | Production (recommended) |
| `feat-{name}`, `fix-{name}` | builds of `feat/*`, `fix/*` branches | Until the branch is deleted | Feature/fix testing |

`main` also rebuilds every Monday at 04:00 UTC, so `latest` gets a new image at least weekly even without commits (this also picks up Edge, Prisma, OneDrive, GlobalProtect and Himmelblau updates).

Each build also gets dated/SHA tags (e.g. `stable-20260703-a1b2c3d`) for pinning/rollback. Old versions are pruned nightly by [`.github/workflows/cleanup.yml`](.github/workflows/cleanup.yml) according to the retention column above; the image currently tagged `latest` or `stable` is never pruned, and each pruned image's cosign signature and attestation are removed with it. Untagged manifests and `feat-*`/`fix-*` versions whose branch no longer exists are removed as well.

## Installing / Switching to DINO

From an existing bootc system (Bazzite, Bluefin, Aurora, Fedora Atomic, etc.):

```bash
# Production (recommended for most users)
sudo bootc switch ghcr.io/boehringer-ingelheim/dino:stable

# Integration testing / newer changes first
sudo bootc switch ghcr.io/boehringer-ingelheim/dino:latest

# Pin to a specific dated build for rollback
sudo bootc switch ghcr.io/boehringer-ingelheim/dino:stable-20260703-a1b2c3d
```

Reboot to complete the switch. All published images are signed with [cosign](https://github.com/sigstore/cosign); the public key is [`cosign.pub`](cosign.pub). See [`docs/image-signing.md`](docs/image-signing.md) for how verification actually works, its guarantees/limits, and incident response for a leaked key.

## How the Build Works

- [`Containerfile`](Containerfile) declares `ARG BASE_IMAGE=ghcr.io/ublue-os/aurora-dx:stable@sha256:…` before the first `FROM`, then does `FROM ${BASE_IMAGE}`. CI and `just build` use this pinned default unless a base image is passed explicitly.
- [`.github/workflows/build.yml`](.github/workflows/build.yml) resolves `STREAM_TAG` from the branch name (`resolve-stream` step) and passes it into `just build`, so the same workflow file drives every stream.
- [`.github/renovate.json5`](.github/renovate.json5) tracks `main` and auto-merges `aurora-dx` digest bumps to the Containerfile every 6 hours; each merge triggers a new build.
- **Himmelblau is built from source**: upstream plans to stop publishing RPM repositories, so the Containerfile's `himmelblau` stage checks out the pinned release tag (`HIMMELBLAU_VERSION`, verified against `HIMMELBLAU_COMMIT`) and runs [`build-rpms.sh`](build_files/himmelblau/build-rpms.sh) in the base image. It renders upstream's own Fedora packaging recipe (`scripts/gen_dockerfiles.py`) for the base image's Fedora release and runs its build dependencies and build command with the pinned `RUST_VERSION` (upstream uses the latest stable Rust; its declared `rust-version` is too old for its locked dependencies). The resulting RPMs become a local repository that [`99-install-himmelblau.sh`](build_files/tasks/99-install-himmelblau.sh) installs from, just like the former upstream repository. Renovate opens PRs (not auto-merged) for new Himmelblau release tags, Rust releases and `cargo-generate-rpm` versions. If upstream changes its recipe in a way [`upstream-recipe.py`](build_files/himmelblau/upstream-recipe.py) doesn't recognize, the build fails instead of skipping the step. The Rust build adds a significant amount of time to each image build.
- Publishing (push/tag/sign) only happens on `push` events (not on pull requests), so PRs build and validate but never publish.
- **Boot smoke test** ([`smoke-test.yml`](.github/workflows/smoke-test.yml), [`tests/smoke/`](tests/smoke)): for `latest` (and manual runs), CI first pushes only the SHA tags. It then installs the new image to a qcow2, boots it headless in QEMU/KVM and checks that the boot finished without unexpected failed units, Himmelblau and GDM (with its greeter) are running, the corporate fonts are installed and every signature key in DINO's `policy.json` entry exists. Only if that passes are the floating tags (`latest`, `latest-YYYYMMDD`) moved to the new digest, and a signed attestation records the passed test. A failing image is never served to machines tracking the stream. `feat-*`/`fix-*` pushes skip the test. Run it locally with `just smoke-test` (needs sudo and KVM).

### Stable Promotion

```text
feat/my-feature (feat-my-feature) → main (latest) → 14 days → stable
```

1. Work happens on a `feat/*` or `fix/*` branch; pushing it publishes a corresponding `feat-{name}` or `fix-{name}` testing image.
2. PR into `main`: CI builds but does not publish. Once merged, `main` publishes `dino:latest` after the smoke test.
3. Every Tuesday, [`promote-stable.yml`](.github/workflows/promote-stable.yml) promotes the newest `latest` image that is at least 14 days old, signed and smoke tested to `stable`. It doesn't rebuild: `stable` gets exactly the digest that ran as `latest`. The run also moves the git tag `stable` to the image's commit and creates a `stable-YYYYMMDD` tag and GitHub Release with the commit and package changelog.

Run the workflow by hand for:

- **Rollback:** `source_tag` = a previous `stable-*` tag (see the [releases](https://github.com/boehringer-ingelheim/dino/releases)).
- **Urgent fixes:** `soak_days` = `0` promotes the newest smoke-tested `latest` image.
- **Preview:** `dry_run` shows what would be promoted.

## What's Customized

| Area | Configured in | What it includes |
|---|---|---|
| Image build tasks | [`build.sh`](build_files/build.sh), [`tasks/`](build_files/tasks) | Copies [`system_files/`](system_files) into the image, then runs numbered task scripts in order. |
| Image signature trust | [`00-configure-image-signing.sh`](build_files/tasks/00-configure-image-signing.sh), [`container public keys`](system_files/usr/lib/pki/containers) | Adds DINO's signing keys to the container policy so signed DINO images can be verified. |
| Browsers and cloud storage | [`01-install-edge-onedrive.sh`](build_files/tasks/01-install-edge-onedrive.sh), [`02-install-paloalto-browser.sh`](build_files/tasks/02-install-paloalto-browser.sh), [`Prisma Browser RPM repo`](system_files/etc/yum.repos.d/prisma-access-browser.repo) | Installs Microsoft Edge as the default browser, Palo Alto Prisma Access Browser as an alternative, and OneDrive. |
| GlobalProtect VPN | [`04-install-globalprotect-networkmanager.sh`](build_files/tasks/04-install-globalprotect-networkmanager.sh), [`GlobalProtect RPM repo`](system_files/etc/yum.repos.d/network-manager-gpclient.repo) | Installs the GlobalProtect NetworkManager service and KDE Plasma 6 connection editor. |
| Display manager | [`98-switch-plasmalogin-for-gdm.sh`](build_files/tasks/98-switch-plasmalogin-for-gdm.sh) | Replaces Plasma Login with GDM. |
| Entra ID sign-in | [`99-install-himmelblau.sh`](build_files/tasks/99-install-himmelblau.sh), [`himmelblau-brew-ownership`](system_files/usr/libexec/himmelblau/logon.d/himmelblau-brew-ownership) | Builds Himmelblau from its release source ([`build_files/himmelblau/`](build_files/himmelblau)), installs and configures it; on first login, assigns `/home/linuxbrew` to the authenticated user's runtime UID/GID. |
| KWallet auto-unlock | [`gdm-password`](system_files/etc/pam.d/gdm-password), [`98-switch-plasmalogin-for-gdm.sh`](build_files/tasks/98-switch-plasmalogin-for-gdm.sh) | Overrides GDM's PAM service to integrate KWallet. Keep the override aligned with Aurora's GDM PAM file when the base image changes. Automatic unlock requires the KWallet password to match the Hello PIN, reducing the wallet's independent password protection. |
| Extra `just` commands | [`60-custom.just`](system_files/usr/share/ublue-os/just/60-custom.just) | Imports optional recipes for `aws-smp`, `onedrive`, `openshift-client`, and `ssh-key-agent`. |

## Local Development

Requires [`just`](https://just.systems/man/en/introduction.html) and [Podman](https://podman.io/) (both preinstalled on Universal Blue images).

```bash
# Build with the digest-pinned default base image from the Containerfile
just build

# Build with a specific output tag
just build dino latest

# Override the base image, e.g. to test against aurora-dx:latest
just build dino latest ghcr.io/ublue-os/aurora-dx:latest
```

Other useful commands:

```bash
just build-qcow2      # Build a bootable QCOW2 VM image
just build-iso        # Build a bootable ISO
just smoke-test       # Boot the image headless and run the CI smoke checks
just check            # Validate Justfile/*.just syntax
just clean            # Remove local build artifacts
```

Configuration such as the image name, description, and registry organization lives in [`image-template.env`](image-template.env) and is loaded automatically by `just` — see that file to adjust branding metadata.

## Disk Images (ISO / QCOW2 / RAW)

[`.github/workflows/build-disk.yml`](.github/workflows/build-disk.yml) builds a QCOW2 and an installer ISO from a published image (default `dino:stable`, selectable with the `image_tag` input) with [bootc-image-builder](https://osbuild.org/docs/bootc/), configured via [`disk_config/disk.toml`](disk_config/disk.toml) and [`disk_config/iso.toml`](disk_config/iso.toml). The installed system keeps tracking the tag the ISO was built from. Results are uploaded to S3 (`upload-to-s3` input) or attached as one workflow artifact per disk type. Trigger it manually from the Actions tab (`workflow_dispatch`); pull requests that change the disk configs build both against `latest` without uploading.

See [Building and testing an installer ISO locally](docs/local-installer-testing.md) for the complete GitHub Actions, download, and Fedora/QEMU workflow, and for the [installer repository workaround](docs/local-installer-testing.md#installer-package-repositories-workaround) the ISO build currently needs.

## Repository Layout

| Path | Purpose |
|---|---|
| [`Containerfile`](Containerfile) | Image build definition; base image injected via `BASE_IMAGE` build-arg |
| [`Justfile`](Justfile) | Build/tag/rechunk/VM commands used locally and in CI |
| [`build_files/`](build_files) | Build entrypoint script, ordered task scripts and the Himmelblau source build |
| [`system_files/`](system_files) | Files copied verbatim into the image (etc, usr, just commands) |
| [`disk_config/`](disk_config) | bootc-image-builder configs for VM/ISO output |
| [`.github/workflows/build.yml`](.github/workflows/build.yml) | Builds, tags, signs, and publishes per stream |
| [`.github/workflows/smoke-test.yml`](.github/workflows/smoke-test.yml), [`tests/smoke/`](tests/smoke) | Boot smoke test that gates the floating stream tags |
| [`.github/workflows/promote-stable.yml`](.github/workflows/promote-stable.yml) | Weekly promotion of a tested `latest` image to `stable` |
| [`.github/workflows/build-disk.yml`](.github/workflows/build-disk.yml) | Builds installable disk images |
| [`.github/workflows/cleanup.yml`](.github/workflows/cleanup.yml) | Prunes old GHCR versions per stream retention policy |
| [`.github/renovate.json5`](.github/renovate.json5) | Automerges base-image digest bumps across streams; tracks Himmelblau release tags |
| [`cosign.pub`](cosign.pub) | Public key to verify image signatures |
| [`docs/image-signing.md`](docs/image-signing.md) | How bootc/rpm-ostree signature verification works, DINO's setup, and key-compromise incident response |

## Community / Upstream

DINO is built on the [Universal Blue](https://universal-blue.org/) project's image template tooling. For general questions about the underlying tooling (not DINO-specific), see:

- [Universal Blue Forums](https://universal-blue.discourse.group/)
- [Universal Blue Discord](https://discord.gg/WEu6BdFEtp)
- [bootc discussion forums](https://github.com/bootc-dev/bootc/discussions)
