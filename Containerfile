# Base image tag/digest is injected by CI based on the branch (main/latest/stable/feat/*).
# The default below is used for local builds when BASE_IMAGE is not overridden.
# This ARG must be declared before the first FROM to be usable in the FROM below.
ARG BASE_IMAGE=ghcr.io/ublue-os/aurora-dx:stable@sha256:1b05ef29d9e25aa6d40802de0375ff7d7ae202f0ea645b0aed11bfec2ad88109

# Himmelblau RPMs, built from source at a pinned release tag with upstream's
# own Fedora packaging recipe (see build_files/himmelblau/build-rpms.sh).
# The builder is the base image itself, so the RPMs link against the exact
# libraries of the final image. Renovate bumps the pins below.
FROM ${BASE_IMAGE} AS himmelblau
# renovate: datasource=github-tags depName=himmelblau-idm/himmelblau
ARG HIMMELBLAU_VERSION=4.0.11
ARG HIMMELBLAU_COMMIT=aee89a7c627082bdf3a29ecdf3258fef46d6d430
# renovate: datasource=crate depName=cargo-generate-rpm
ARG CARGO_GENERATE_RPM_VERSION=0.21.1
# Upstream's recipe uses the latest stable Rust; its declared rust-version
# lags behind what its locked dependencies need, so a pin is kept here.
# renovate: datasource=github-releases depName=rust-lang/rust
ARG RUST_VERSION=1.100.1
RUN --mount=type=bind,source=build_files/himmelblau,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    /ctx/build-rpms.sh

# Allow build scripts to be referenced without being copied into the final image
FROM scratch AS ctx
COPY build_files /
COPY system_files /system_files
COPY --from=himmelblau /out /himmelblau-rpms

# Base Image
FROM ${BASE_IMAGE}
# ... and so on, here are more base images
# Universal Blue Images: https://github.com/orgs/ublue-os/packages
# Fedora base image: quay.io/fedora/fedora-bootc:44
# CentOS base images: quay.io/centos-bootc/centos-bootc:stream10

### [IM]MUTABLE /opt
## Some bootable images, like Fedora, have /opt symlinked to /var/opt, in order to
## make it mutable/writable for users. However, some packages write files to this directory,
## thus its contents might be wiped out when bootc deploys an image, making it troublesome for
## some packages. Eg, google-chrome, docker-desktop.
##
## Uncomment the following line if one desires to make /opt immutable and be able to be used
## by the package manager.

RUN rm /opt && mkdir /opt

### MODIFICATIONS
## make modifications desired in your image and install packages by modifying the build.sh script
## the following RUN directive does all the things required to run "build.sh" as recommended.

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    /ctx/build.sh

### LINTING
## Verify final image and contents are correct.
RUN bootc container lint
