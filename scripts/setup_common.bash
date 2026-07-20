#!/usr/bin/env bash
#
# Shared dependency-installation helpers for the kernel_sdf workspace.
# This file is *sourced* by the per-release setup_ubuntu_<version>.bash scripts;
# it is not meant to be executed directly.
#
# The functions here install everything needed to configure and build the core
# (non-ROS) kernel_sdf C++ workspace: erl_cmake_tools, erl_common, erl_covariance,
# erl_gaussian_process, erl_geometry and erl_gp_sdf. ROS packages (erl_*_ros,
# erl_*_msgs, erl_geometry_rviz_plugin) additionally require a ROS distribution and
# are set up separately via catkin/colcon.

set -euo pipefail

# Use sudo only when we are not already root (works both in bare containers and
# on a normal user machine).
if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi
export DEBIAN_FRONTEND=noninteractive

NPROC="${SETUP_NPROC:-$(nproc)}"   # override with SETUP_NPROC to cap build parallelism

# Pinned third-party versions (kept in sync with the per-package reference scripts).
ABSEIL_TAG="20240722.1"
NANOFLANN_TAG="v1.7.1"
QHULL_TAG="2020.2"
OPEN3D_COMMIT="1e7b174"
CMAKE_MIN="3.24.0"   # minimum CMake required by Open3D 0.19

log() { echo -e "\n\033[1;34m==> $*\033[0m"; }

apt_update() { $SUDO apt-get update; }

apt_install() { $SUDO apt-get install -y "$@"; }

# The plplot Ada runtime package carries a version suffix that drifts across
# releases (libplplotada4 on 20.04, 4.1 on 22.04, 4.2 on 24.04/26.04, ...).
# Detect the highest available one instead of hardcoding it per release.
detect_plplot_ada() {
    apt-cache pkgnames 2>/dev/null | grep -E '^libplplotada[0-9]' | sort -V | tail -1
}

# Base C++ / Python build dependencies common to all supported Ubuntu releases.
#   $@ (opt): extra release-specific packages (e.g. libabsl-dev, libqhull-dev)
install_base_apt() {
    local plplot_ada; plplot_ada="$(detect_plplot_ada || true)"
    log "Installing base apt dependencies (plplot-ada: ${plplot_ada:-none found})"
    apt_install \
        sudo apt-utils software-properties-common lsb-release ca-certificates \
        wget curl git zsh build-essential cmake ccache pkg-config \
        python3 python3-pip python3-dev \
        intel-mkl-full liblapack-dev liblapacke-dev libomp-dev libeigen3-dev \
        libfmt-dev libboost-all-dev nlohmann-json3-dev libopencv-dev \
        libplplot-dev libplplot-java libplplot-data ${plplot_ada:+"${plplot_ada}"} \
        plplot-tcl-dev plplot-driver-cairo python3-plplot libcairomm-1.0-dev \
        libyaml-cpp-dev pybind11-dev libgtest-dev libjsoncpp-dev \
        libzip-dev zipcmp zipmerge ziptool \
        "$@"
}

# plplot ships broken python .so stubs; touch them so downstream imports/find_package
# do not fail. (Harmless if the files already exist.)
patch_plplot() {
    log "Patching plplot python stubs"
    $SUDO touch /usr/lib/python3/dist-packages/_Pltk_init.so \
                /usr/lib/python3/dist-packages/_plplotc.so \
                /usr/lib/python3/dist-packages/plplot_pyqt5.so \
                /usr/bin/pltek 2>/dev/null || true

    # plplot's cmake package (24.04+) hard-fails find_package(plplot) via a
    # FATAL_ERROR when an imported binding target references a file that is not
    # installed — e.g. the Octave .oct (needs the heavy octave-plplot) or the
    # static Ada lib libplplotada_static.a (not packaged at all). erl uses none of
    # those bindings (only the cairo driver), so drop the export fragments whose
    # referenced files are missing. Release-independent (adapts to whatever is absent).
    local dir cfg base p missing
    for dir in /usr/lib/*/cmake/plplot; do
        [ -d "${dir}" ] || continue
        for cfg in "${dir}"/export_*-*.cmake; do
            [ -e "${cfg}" ] || continue
            missing=0
            while read -r p; do
                case "${p}" in /*) [ -e "${p}" ] || missing=1 ;; esac
            done < <(grep -oE '"/[^"]+"' "${cfg}" | tr -d '"')
            if [ "${missing}" -eq 1 ]; then
                base="${cfg%-*.cmake}"
                log "Removing broken plplot export fragment: $(basename "${base}")"
                $SUDO rm -f "${base}.cmake" "${base}"-*.cmake
            fi
        done
    done
}

# Older yaml-cpp (20.04) ships a cmake config with a wrong relative include path.
patch_yaml_cpp_config() {
    log "Patching yaml-cpp cmake config include path"
    local cfg=/usr/lib/x86_64-linux-gnu/cmake/yaml-cpp/yaml-cpp-config.cmake
    [ -f "${cfg}" ] && $SUDO sed -i 's#\.\./\.\./\.\./\.\./\.\./include#../../../../include#g' "${cfg}" || true
}

# Open3D 0.19 (our pinned commit) does not compile with gcc >= 15: its SizeVector /
# Tensor headers fail under the stricter template parsing. Because the workspace
# #includes those headers, both Open3D and erl must use the same older gcc. Install
# and select gcc/g++-<v> as the default toolchain (used on Ubuntu 26.04).
use_gcc_version() {
    local v="$1"
    log "Selecting gcc/g++-${v} as default (Open3D 0.19 needs gcc < 15)"
    apt_install "gcc-${v}" "g++-${v}"
    $SUDO update-alternatives --install /usr/bin/gcc gcc "/usr/bin/gcc-${v}" 100 \
                              --slave   /usr/bin/g++ g++ "/usr/bin/g++-${v}"
    $SUDO update-alternatives --set gcc "/usr/bin/gcc-${v}"
    hash -r
    gcc --version | head -1
}

enable_openmp_spincount() {
    grep -q GOMP_SPINCOUNT /etc/profile 2>/dev/null || \
        echo "export GOMP_SPINCOUNT=1" | $SUDO tee -a /etc/profile >/dev/null
}

# Install CMake >= ${CMAKE_MIN} into /usr/local, but only when the system cmake is
# older (avoids downgrading a newer distro cmake on 24.04+).
ensure_cmake() {
    local have=""
    if command -v cmake >/dev/null 2>&1; then
        have="$(cmake --version | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')"
    fi
    if [ -n "${have}" ] && [ "$(printf '%s\n%s\n' "${CMAKE_MIN}" "${have}" | sort -V | head -1)" = "${CMAKE_MIN}" ]; then
        log "System CMake ${have} >= ${CMAKE_MIN}, keeping it"
        return
    fi
    log "Installing CMake ${CMAKE_MIN} (system has: ${have:-none})"
    local sh="cmake-${CMAKE_MIN}-linux-x86_64.sh"
    wget -q "https://github.com/Kitware/CMake/releases/download/v${CMAKE_MIN}/${sh}"
    chmod +x "${sh}"
    $SUDO ./"${sh}" --skip-license --prefix=/usr/local
    rm -f "${sh}"
    hash -r
}

install_abseil_from_source() {
    if [ -d /usr/local/include/absl ] || [ -f /usr/local/lib/cmake/absl/abslConfig.cmake ]; then
        log "abseil-cpp already installed under /usr/local, skipping"; return
    fi
    log "Building abseil-cpp ${ABSEIL_TAG} (no libabsl-dev on this release)"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone --depth 1 --branch "${ABSEIL_TAG}" https://github.com/abseil/abseil-cpp.git
        cmake -S abseil-cpp -B abseil-cpp/build -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_CXX_STANDARD=17 -DBUILD_SHARED_LIBS=ON -DABSL_PROPAGATE_CXX_STD=ON \
            -DCMAKE_CXX_FLAGS="-DNDEBUG"
        cmake --build abseil-cpp/build -j"${NPROC}"
        $SUDO cmake --install abseil-cpp/build
    )
    rm -rf "${d}"
}

install_nanoflann_from_source() {
    if [ -f /usr/local/include/nanoflann.hpp ]; then
        log "nanoflann already installed, skipping"; return
    fi
    log "Building nanoflann ${NANOFLANN_TAG}"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone --depth 1 --branch "${NANOFLANN_TAG}" https://github.com/jlblancoc/nanoflann.git
        cmake -S nanoflann -B nanoflann/build -DCMAKE_BUILD_TYPE=Release \
            -DNANOFLANN_BUILD_EXAMPLES=OFF -DNANOFLANN_BUILD_TESTS=OFF
        $SUDO cmake --install nanoflann/build
    )
    rm -rf "${d}"
}

install_qhull_from_source() {
    if ls /usr/local/include/libqhullcpp/Qhull.h >/dev/null 2>&1; then
        log "qhull (with qhullcpp) already installed, skipping"; return
    fi
    log "Building qhull ${QHULL_TAG} (no suitable libqhull-dev on this release)"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone --depth 1 --branch "${QHULL_TAG}" https://github.com/qhull/qhull.git
        cmake -S qhull -B qhull/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_SKIP_RPATH=ON \
            -DCMAKE_C_FLAGS="-fPIC -ffat-lto-objects" -DCMAKE_CXX_FLAGS="-fPIC -ffat-lto-objects"
        cmake --build qhull/build -j"${NPROC}"
        $SUDO cmake --install qhull/build
    )
    rm -rf "${d}"
}

install_open3d_from_source() {
    if [ -d /usr/local/lib/cmake/Open3D ]; then
        log "Open3D already installed under /usr/local, skipping"; return
    fi
    log "Building Open3D @ ${OPEN3D_COMMIT} (this is the long step)"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone https://github.com/isl-org/Open3D.git
        cd Open3D
        git checkout "${OPEN3D_COMMIT}"
        # CMake >= 4.0 (Ubuntu 26.04) rejects the pre-3.5 cmake_minimum_required in
        # some of Open3D's bundled 3rd-party projects (e.g. turbojpeg). This env var
        # (honored by CMake >= 3.31, ignored by older) supplies a floor for the main
        # configure and every ExternalProject sub-build. Harmless on 20.04–24.04.
        export CMAKE_POLICY_VERSION_MINIMUM=3.5
        # Use 'echo y' (one line) rather than 'yes' — 'yes' keeps writing after the
        # script exits and raises SIGPIPE (141), which aborts under pipefail/errexit.
        echo y | ./util/install_deps_ubuntu.sh
        # OPEN3D_EXTRA_CMAKE_ARGS lets a release add flags, e.g. -DUSE_SYSTEM_EIGEN3=ON
        # on 22.04+ (20.04 omits it: focal ships Eigen 3.3 < the 3.4 Open3D needs).
        cmake -S . -B build \
            -DBUILD_SHARED_LIBS=ON -DCMAKE_BUILD_TYPE=Release \
            -DUSE_SYSTEM_FMT=ON -DUSE_SYSTEM_GOOGLETEST=ON -DUSE_SYSTEM_JSONCPP=ON \
            -DUSE_SYSTEM_NANOFLANN=ON -DUSE_SYSTEM_PYBIND11=ON -DUSE_SYSTEM_QHULLCPP=ON \
            -DGLIBCXX_USE_CXX11_ABI=ON -DBUILD_PYTHON_MODULE=OFF -DBUILD_EXAMPLES=OFF \
            -DBUILD_UNIT_TESTS=OFF -DBUILD_BENCHMARKS=OFF ${OPEN3D_EXTRA_CMAKE_ARGS:-}
        cmake --build build -j"${NPROC}"
        $SUDO cmake --install build
    )
    rm -rf "${d}"
}
