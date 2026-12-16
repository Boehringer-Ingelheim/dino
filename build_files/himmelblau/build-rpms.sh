#!/bin/bash
# Builds the Himmelblau RPMs from the source of a pinned release tag with
# upstream's own Fedora packaging recipe, and publishes them as a local dnf
# repository in /out for tasks/99-install-himmelblau.sh.

set -ouex pipefail

: "${HIMMELBLAU_VERSION:?}" "${HIMMELBLAU_COMMIT:?}" "${CARGO_GENERATE_RPM_VERSION:?}" "${RUST_VERSION:?}"

HERE=$(dirname "$(readlink -f "$0")")
SRC=/var/tmp/himmelblau
OUT=/out
export CARGO_HOME=/var/cache/himmelblau-build/cargo
export RUSTUP_HOME=/var/cache/himmelblau-build/rustup
export PATH="${CARGO_HOME}/bin:${PATH}"

dnf install -y createrepo_c git python3 rustup

git clone --depth 1 --branch "${HIMMELBLAU_VERSION}" \
    https://github.com/himmelblau-idm/himmelblau.git "${SRC}"
commit=$(git -C "${SRC}" rev-parse HEAD)
if [[ "${commit}" != "${HIMMELBLAU_COMMIT}" ]]; then
    echo "Himmelblau tag ${HIMMELBLAU_VERSION} is ${commit}, expected ${HIMMELBLAU_COMMIT}." >&2
    exit 1
fi
cd "${SRC}"

# Upstream's recipe for the Fedora release of the base image.
DIST="fedora$(rpm -E %fedora)"
python3 scripts/gen_dockerfiles.py --out images --only "${DIST}"
DOCKERFILE="images/Dockerfile.${DIST}"
if [[ ! -f "${DOCKERFILE}" ]]; then
    echo "Himmelblau ${HIMMELBLAU_VERSION} has no packaging recipe for ${DIST}." >&2
    exit 1
fi

# Unlike upstream, the builder is not updated, so it links against the
# same library versions as the final image.
mapfile -t deps < <(python3 "${HERE}/upstream-recipe.py" deps "${DOCKERFILE}")
dnf install -y "${deps[@]}"

rustup-init -y --no-modify-path --profile minimal --default-toolchain "${RUST_VERSION}"
cargo install --locked "cargo-generate-rpm@${CARGO_GENERATE_RPM_VERSION}"

export CARGO_PATCH_ARG=""
# Atomic images ship unpackaged authselect vendor profiles that hard-code
# altfiles. Upstream derives its authselect profile from the stock Fedora
# ones (which keep the with-altfiles feature), so hide them in this builder.
for profile in /usr/share/authselect/vendor/*; do
    rpm -qf "${profile}" >/dev/null 2>&1 || rm -rf "${profile}"
done
sh -c "$(python3 "${HERE}/upstream-recipe.py" build "${DOCKERFILE}")"

mkdir -p "${OUT}"
cp -v target/generate-rpm/*.rpm "${OUT}/"
createrepo_c "${OUT}"

cd /
rm -rf "${SRC}"
