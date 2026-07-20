#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# Ubuntu 20.04 (Focal). Run after cloning the repository:
#
#     bash scripts/setup_ubuntu_20.04.bash
#
# Uses sudo for apt / system installs when not run as root.

set -euo pipefail
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
# shellcheck source=setup_common.bash
source "${SCRIPT_DIR}/setup_common.bash"

apt_update
# 20.04: abseil and qhull are not packaged suitably, so they are built from
# source below. (plplot-ada is auto-detected in install_base_apt.)
install_base_apt octave-plplot

patch_plplot
patch_yaml_cpp_config
enable_openmp_spincount

install_abseil_from_source     # no libabsl-dev on 20.04
ensure_cmake                   # 20.04 ships CMake 3.16, Open3D needs >= 3.24
install_nanoflann_from_source
install_qhull_from_source      # no libqhull-dev with qhullcpp on 20.04
# 20.04 keeps Open3D's bundled Eigen (focal Eigen 3.3 < the 3.4 Open3D wants).
install_open3d_from_source

log "Ubuntu 20.04 setup complete. Configure the workspace with:"
echo "    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j\$(nproc)"
