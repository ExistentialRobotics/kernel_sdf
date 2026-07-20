#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# Ubuntu 26.04. Run after cloning the repository:
#
#     bash scripts/setup_ubuntu_26.04.bash
#
# Uses sudo for apt / system installs when not run as root.

set -euo pipefail
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
# shellcheck source=setup_common.bash
source "${SCRIPT_DIR}/setup_common.bash"

apt_update
install_base_apt libabsl-dev libqhull-dev python3-vedo python3-tqdm

# 26.04 defaults to gcc-15, which cannot compile Open3D 0.19's headers. Pin gcc-14
# as the default toolchain for both Open3D and the workspace.
use_gcc_version 14

patch_plplot
enable_openmp_spincount

ensure_cmake                   # 26.04 ships a recent CMake (>= 3.24) -> kept as-is
install_nanoflann_from_source
install_open3d_from_source     # abseil + qhull come from apt

log "Ubuntu 26.04 setup complete. gcc-14 is pinned as default (Open3D 0.19 needs gcc < 15)."
log "Configure the workspace with:"
echo "    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j\$(nproc)"
