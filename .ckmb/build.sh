#!/usr/bin/env bash

set -exo pipefail

### Install dependencies ###
export DEBIAN_FRONTEND=noninteractive
echo "debconf debconf/frontend select Noninteractive" | debconf-set-selections
TARGETARCH="$(dpkg --print-architecture)"
source /etc/os-release
UBUNTU_VERSION="ubuntu${VERSION_ID//./}"

# Configure CUDA repository
if [ "$TARGETARCH" = "amd64" ]; then
    NVARCH=x86_64
else
    NVARCH=sbsa
fi
curl -fsSLO "https://developer.download.nvidia.com/compute/cuda/repos/${UBUNTU_VERSION}/${NVARCH}/cuda-keyring_1.1-1_all.deb"
dpkg -i cuda-keyring_1.1-1_all.deb

apt-get update && apt-get install -y --no-install-recommends \
    apt-utils \
    build-essential \
    ca-certificates \
    curl \
    dpkg-dev \
    file \
    libelf-dev \
    libglvnd-dev \
    pkg-config


### Create config ###
# At this point 2 variables are available:
# - $CKMB_KERNEL_FULL_VERSION (e.g. `6.8.0-1032-aws`)
# - $CKMB_VERSION (e.g. `580`)
mkdir -p /ckmb

KERNEL_VERSION=$CKMB_KERNEL_FULL_VERSION
DRIVER_BRANCH=$CKMB_VERSION
echo "DRIVER_BRANCH=$DRIVER_BRANCH" > /ckmb/versions.env
echo "TARGETARCH=$TARGETARCH" >> /ckmb/versions.env
if [ "$DRIVER_BRANCH" -lt 580 ]; then
    echo "ERROR: driver branch ${DRIVER_BRANCH} is not supported, only R580 and later are" >&2
    exit 1
fi

MODULES_VERSION=$(apt-cache madison "linux-modules-nvidia-$DRIVER_BRANCH-server-open-$KERNEL_VERSION" | awk 'NR==1 {print $3}')
# The precompiled modules require one exact driver version (nvidia-kernel-common >= X and <= X-1)
DRIVER_VERSION=$(apt-cache show "linux-modules-nvidia-${DRIVER_BRANCH}-server-open-${KERNEL_VERSION}=${MODULES_VERSION}" \
    | grep -oP "nvidia-kernel-common-${DRIVER_BRANCH}-server \(>= \K[0-9.]+" | sort -u)
FULL_DRIVER_VERSION=$(apt-cache madison "nvidia-utils-${DRIVER_BRANCH}-server" \
    | awk -v v="${DRIVER_VERSION}-" 'index($3, v) == 1 && !found {print $3; found = 1}')
: "${FULL_DRIVER_VERSION:?driver ${DRIVER_VERSION} required by the modules is no longer in the archive}"


### Download driver and related packages ###
# Download apt packages
BASE_PACKAGES=(
    "nvidia-utils-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "nvidia-headless-no-dkms-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-decode-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-extra-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-encode-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-fbc1-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-gl-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "linux-modules-nvidia-${DRIVER_BRANCH}-server-open-${KERNEL_VERSION}=${MODULES_VERSION}"
    "linux-signatures-nvidia-${KERNEL_VERSION}=${MODULES_VERSION}"
    infiniband-diags
    nvlsm
    perl
    "libnvidia-nscq=${DRIVER_VERSION}*"
    "nvidia-modprobe=${DRIVER_VERSION}*"
    "nvidia-kernel-common-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "nvidia-kernel-source-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-compute-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "nvidia-compute-utils-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    "libnvidia-cfg1-${DRIVER_BRANCH}-server=${FULL_DRIVER_VERSION}"
    pciutils
)
# Proprietary kernel modules are not published from R615, only the open ones
if [ "$DRIVER_BRANCH" -lt 615 ]; then
    BASE_PACKAGES+=(
        "linux-modules-nvidia-${DRIVER_BRANCH}-server-${KERNEL_VERSION}=${MODULES_VERSION}"
        "linux-objects-nvidia-${DRIVER_BRANCH}-server-${KERNEL_VERSION}=${MODULES_VERSION}"
    )
fi
# Get fabric manager and IMEX from the CUDA repository
if [ "$DRIVER_BRANCH" -ge 620 ]; then
    # From R620, fabric manager and IMEX ship as -direct packages versioned independently of the
    # driver. nvidia-driver-pinning pins them and their libraries to the versions matching the driver.
    apt-get install -y --no-install-recommends "nvidia-driver-pinning-${DRIVER_VERSION}"
    BASE_PACKAGES+=(nvidia-fabricmanager-direct nvidia-imex-direct)
else
    BASE_PACKAGES+=("nvidia-fabricmanager=${DRIVER_VERSION}*" "nvidia-imex=${DRIVER_VERSION}*")
fi
# libnvsdm packages are not available for arm64
if [ "$TARGETARCH" = "amd64" ]; then
    BASE_PACKAGES+=("libnvsdm=${DRIVER_VERSION}*")
fi
if [[ "$KERNEL_VERSION" == 6.* ]]; then
    # On old kernels, not all kernel modules are available in the linux-modules package
    BASE_PACKAGES+=("linux-modules-extra-${KERNEL_VERSION}")
fi
if [ "${KERNEL_VERSION##*-}" = "azure" ]; then \
    # Download GRID driver and its dependencies: kernel headers, dkms, linux-modules (for video.ko) — Azure only
    # linux-modules contains video.ko which nvidia-modeset depends on for __acpi_video_get_backlight_type symbol
    BASE_PACKAGES+=("linux-headers-${KERNEL_VERSION}" "linux-modules-${KERNEL_VERSION}" dkms python3-minimal build-essential)
fi
# Use an empty dpkg status so apt downloads the full dependency closure of the pinned versions,
# not only what is missing from this build container
: > /tmp/empty-dpkg-status
mkdir -p /ckmb/apt-cache/pool/partial
apt-get install -y --download-only --no-install-recommends \
    -o Dir::State::status=/tmp/empty-dpkg-status \
    -o Dir::Cache::archives="/ckmb/apt-cache/pool" \
    "${BASE_PACKAGES[@]}"

# Create local apt repository
cd /ckmb/apt-cache
dpkg-scanpackages pool /dev/null > Packages
sed -i 's|^Filename: /ckmb/apt-cache/|Filename: |' Packages
gzip -9c Packages > Packages.gz
cd -

# Download Azure GRID drivers
cp dd_scripts/grid-driver /ckmb/grid-driver
if [ "${KERNEL_VERSION##*-}" = "azure" ]; then
    # TODO: Azure supports only several GRID driver versions. Temporary hardcode the version.
    ./dd_scripts/download_azure_grid_driver.sh "580.178.04";
fi


### Copy nvidia-driver executable ###
cp dd_scripts/nvidia-driver /ckmb/nvidia-driver
