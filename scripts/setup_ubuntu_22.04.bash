#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# Ubuntu 22.04 (Jammy). Run after cloning the repository:
#
#     bash scripts/setup_ubuntu_22.04.bash
#
# Uses sudo for apt / system installs when not run as root.

set -euo pipefail
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
# shellcheck source=setup_common.bash
source "${SCRIPT_DIR}/setup_common.bash"

apt_update
# 22.04: abseil (libabsl-dev) and qhull (libqhull-dev, provides qhullcpp) are
# packaged. (plplot-ada is auto-detected in install_base_apt.)
install_base_apt libabsl-dev libqhull-dev python3-vedo python3-tqdm

patch_plplot
enable_openmp_spincount

ensure_cmake                   # 22.04 ships CMake 3.22, Open3D needs >= 3.24
install_nanoflann_from_source
install_open3d_from_source     # abseil + qhull come from apt

log "Ubuntu 22.04 setup complete. Configure the workspace with:"
echo "    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j\$(nproc)"
