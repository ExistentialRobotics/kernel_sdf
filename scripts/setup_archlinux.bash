#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# Arch Linux (rolling). Run after cloning the repository:
#
#     bash scripts/setup_archlinux.bash
#
# Uses sudo for pacman / system installs when not run as root. Set SETUP_NPROC to
# cap build parallelism. Set SETUP_PACMAN_ONLY=1 to install only the pacman
# packages and exit (handy for CI / quick validation without the long source builds).
#
# Arch specifics vs. the Ubuntu scripts:
#   * Packages come from pacman (qhull ships the qhullcpp target erl needs); only Open3D
#     is built from source, while nanoflann and plplot come from the AUR (not in the
#     official repos). Everything builds with the system gcc (>= 15).
#   * Open3D 0.19 needs three tweaks to build with gcc >= 15 (applied in
#     install_open3d_archlinux, so no older gcc toolchain is needed): add <cstdint> to
#     SmallVector.h and <memory>/<functional> to rendering/Renderer.h (libstdc++ 15 no
#     longer pulls these in transitively), and drop Open3D's default -Werror (gcc 15+
#     raises new false-positive warnings, e.g. -Warray-bounds).
#   * Intel MKL comes from the official intel-oneapi-toolkit meta-package (~9 GiB; the
#     full oneAPI toolkit) and installs under /opt, so we register its lib dir with
#     ldconfig for runtime linking. This keeps the Linux default ERL_USE_INTEL_MKL=ON
#     working; pass -DERL_USE_INTEL_MKL=OFF
#     to fall back to the system LAPACK/LAPACKE instead.

set -euo pipefail
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"
# Reuse the shared, apt-agnostic helpers: log(), the OPEN3D_COMMIT pin, NPROC, SUDO,
# ensure_cmake and enable_openmp_spincount. The apt-specific helpers in that file
# (install_base_apt, patch_plplot, use_gcc_version, install_*_from_source, ...) are
# not used here — Arch gets its deps from pacman/AUR instead.
# shellcheck source=setup_common.bash
source "${SCRIPT_DIR}/setup_common.bash"

# --------------------------------------------------------------------------- #
# pacman helpers
# --------------------------------------------------------------------------- #

pacman_sync() {
    # Full -Syu first: on a rolling distro, installing onto a partially-updated
    # system (plain -Sy) is unsupported and can pull mismatched libraries.
    log "Synchronizing and upgrading the system (pacman -Syu)"
    $SUDO pacman -Syu --noconfirm --needed
}

pacman_install() { $SUDO pacman -S --needed --noconfirm "$@"; }

# Official-repo build/runtime dependencies for the core workspace + Open3D.
install_base_pacman() {
    log "Installing base pacman dependencies"
    pacman_install \
        base-devel gcc cmake ccache pkgconf git wget curl zsh sudo \
        python python-pip python-numpy python-scipy python-matplotlib python-tqdm \
        intel-oneapi-toolkit lapack lapacke cblas openmp eigen \
        fmt boost boost-libs nlohmann-json opencv \
        yaml-cpp pybind11 gtest jsoncpp libzip cairomm \
        abseil-cpp qhull \
        onetbb assimp glew glfw vtk libpng libjpeg-turbo zlib \
        mesa glu libx11 libxrandr libxinerama libxcursor libxi \
        libc++ libc++abi
    # NOTE: Arch's qhull ships libqhullcpp + the Qhull::qhullcpp / Qhull::qhull_r CMake
    # targets erl needs, so no source build is required. nanoflann is header-only and
    # comes from the AUR (see the AUR section; AUR ships 1.10.x, newer than the pinned
    # NANOFLANN_TAG but API-compatible for both erl and Open3D's USE_SYSTEM_NANOFLANN).
}

# intel-oneapi-toolkit installs MKL under /opt (outside the default linker search path);
# make its shared libraries findable at runtime. erl builds MKL as sequential+dynamic, so
# only the MKL libs are needed (no libiomp5).
register_mkl_ldconfig() {
    local libdir
    libdir="$(ls -d /opt/intel/oneapi/mkl/*/lib 2>/dev/null | sort -V | tail -1 || true)"
    [ -n "${libdir}" ] || { log "Intel MKL not found under /opt, skipping ldconfig"; return 0; }
    log "Registering Intel MKL lib dir with ldconfig: ${libdir}"
    echo "${libdir}" | $SUDO tee /etc/ld.so.conf.d/erl-intel-mkl.conf >/dev/null
    $SUDO ldconfig
}

# --------------------------------------------------------------------------- #
# AUR helpers (makepkg cannot run as root, so build under a throwaway user when needed)
# --------------------------------------------------------------------------- #

AUR_BUILD_USER="${SETUP_AUR_USER:-aurbuild}"
AUR_RUNAS=()   # command prefix used to drop to a non-root build user (empty => run as self)

ensure_aur_build_user() {
    if [ "$(id -u)" -ne 0 ]; then
        # Already a normal user: run makepkg directly; its `-s` will use `sudo pacman`
        # (may prompt for your password).
        AUR_RUNAS=()
        return
    fi
    if ! id "${AUR_BUILD_USER}" >/dev/null 2>&1; then
        log "Creating AUR build user '${AUR_BUILD_USER}' (makepkg refuses to run as root)"
        useradd -m -s /bin/bash "${AUR_BUILD_USER}"
    fi
    # makepkg -s installs build deps via pacman; grant the build user passwordless pacman.
    echo "${AUR_BUILD_USER} ALL=(ALL) NOPASSWD: /usr/bin/pacman" \
        | $SUDO tee /etc/sudoers.d/erl-aurbuild >/dev/null
    $SUDO chmod 0440 /etc/sudoers.d/erl-aurbuild
    AUR_RUNAS=(sudo -u "${AUR_BUILD_USER}")
}

# First AUR helper (paru/yay) found on PATH, or empty. Such helpers refuse to run as
# root, so they are only usable when the script runs as a normal user.
detect_aur_helper() {
    local h
    for h in paru yay; do
        command -v "${h}" >/dev/null 2>&1 && { echo "${h}"; return; }
    done
}

# aur_install <pkg> [pkg...] : ensure each AUR package is installed.
#   1. Skip packages already installed (checked BEFORE any build-user/helper setup, so an
#      up-to-date host is left untouched — no throwaway user, no sudoers edits, no rebuild).
#   2. For the rest, prefer an existing AUR helper (paru/yay) when running as a normal user.
#   3. Otherwise fall back to a manual git-clone + makepkg build (under a throwaway non-root
#      user when running as root, e.g. in a container).
aur_install() {
    local pkg missing=()
    for pkg in "$@"; do
        if pacman -Qi "${pkg}" >/dev/null 2>&1; then
            log "AUR package ${pkg} already installed, skipping"
        else
            missing+=("${pkg}")
        fi
    done
    [ "${#missing[@]}" -eq 0 ] && return 0

    local helper=""; [ "$(id -u)" -ne 0 ] && helper="$(detect_aur_helper)"
    if [ -n "${helper}" ]; then
        log "Installing AUR packages with ${helper}: ${missing[*]}"
        "${helper}" -S --needed --noconfirm "${missing[@]}"
        return
    fi

    ensure_aur_build_user
    local d
    for pkg in "${missing[@]}"; do
        log "Building AUR package from source: ${pkg}"
        d="$(mktemp -d)"
        git clone --depth 1 "https://aur.archlinux.org/${pkg}.git" "${d}/${pkg}"
        # The build dir must be writable by the (non-root) build user.
        [ "$(id -u)" -eq 0 ] && $SUDO chown -R "${AUR_BUILD_USER}:${AUR_BUILD_USER}" "${d}"
        ( cd "${d}/${pkg}" && "${AUR_RUNAS[@]}" makepkg -si --noconfirm --needed )
        rm -rf "${d}"
    done
}

# Arch-specific Open3D build. Unlike the Ubuntu path we cannot run util/install_deps_ubuntu.sh;
# the required system deps are installed via pacman above. Builds with the system gcc (>= 15)
# after adding the missing <cstdint> include (see the fix below).
install_open3d_archlinux() {
    # Skip if Open3D is already available to CMake, whether from a distro/AUR package
    # (the 'open3d' package installs Open3DConfig.cmake under /usr) or a previous
    # from-source build here (/usr/local). The old check only looked at /usr/local, so
    # an already-installed AUR 'open3d' under /usr got rebuilt needlessly.
    if pacman -Qq open3d >/dev/null 2>&1 \
       || ls /usr/lib/cmake/Open3D*/Open3DConfig.cmake >/dev/null 2>&1 \
       || ls /usr/local/lib/cmake/Open3D*/Open3DConfig.cmake >/dev/null 2>&1; then
        log "Open3D already installed (system/AUR package or /usr[/local]); skipping source build"
        return
    fi
    log "Building Open3D @ ${OPEN3D_COMMIT} with $(gcc -dumpversion) (this is the long step)"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone https://github.com/isl-org/Open3D.git
        cd Open3D
        git checkout "${OPEN3D_COMMIT}"
        # gcc >= 15 fix: Open3D's vendored SmallVector.h uses uint32_t/uint64_t but
        # libstdc++ 15 no longer transitively includes <cstdint> from <cstring> etc.,
        # so the core/Tensor/SizeVector chain fails to compile. Add it (mirrors the
        # fix LLVM made upstream). Idempotent.
        grep -q '#include <cstdint>' cpp/open3d/core/SmallVector.h || \
            sed -i 's|#include <cstring>|#include <cstring>\n#include <cstdint>|' \
                cpp/open3d/core/SmallVector.h
        # gcc >= 15 emits new -Wall/-Wextra diagnostics (e.g. false-positive
        # -Warray-bounds in MemoryManagerCached.cpp) that Open3D's default -Werror
        # turns fatal. Drop -Werror so the build isn't blocked by upstream warnings.
        sed -i 's/ -Werror//g' cmake/Open3DShowAndAbortOnWarning.cmake
        # gcc >= 15 fix: Renderer.h uses std::shared_ptr/std::function without including
        # <memory>/<functional> (libstdc++ 15 no longer pulls them in transitively).
        grep -q '#include <memory>' cpp/open3d/visualization/rendering/Renderer.h || \
            sed -i 's|#include "open3d/visualization/rendering/RendererHandle.h"|&\n\n#include <functional>\n#include <memory>|' \
                cpp/open3d/visualization/rendering/Renderer.h
        # CMake >= 4.0 rejects the pre-3.5 cmake_minimum_required in some bundled
        # 3rd-party projects; this env var supplies a floor (honored by CMake >= 3.31).
        export CMAKE_POLICY_VERSION_MINIMUM=3.5
        cmake -S . -B build \
            -DBUILD_SHARED_LIBS=ON -DCMAKE_BUILD_TYPE=Release \
            -DUSE_SYSTEM_FMT=ON -DUSE_SYSTEM_GOOGLETEST=ON -DUSE_SYSTEM_JSONCPP=ON \
            -DUSE_SYSTEM_NANOFLANN=ON -DUSE_SYSTEM_PYBIND11=ON -DUSE_SYSTEM_QHULLCPP=ON \
            -DGLIBCXX_USE_CXX11_ABI=ON -DBUILD_PYTHON_MODULE=OFF -DBUILD_EXAMPLES=OFF \
            -DBUILD_UNIT_TESTS=OFF -DBUILD_BENCHMARKS=OFF
        cmake --build build -j"${NPROC}"
        $SUDO cmake --install build
    )
    rm -rf "${d}"
}

# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #

pacman_sync
install_base_pacman
register_mkl_ldconfig

if [ -n "${SETUP_PACMAN_ONLY:-}" ]; then
    log "SETUP_PACMAN_ONLY set — pacman packages installed, skipping source/AUR builds."
    exit 0
fi

enable_openmp_spincount
ensure_cmake                   # Arch ships a recent CMake (>= 3.24) -> kept as-is

aur_install nanoflann          # header-only; from the AUR (not in the official repos)
aur_install plplot             # required: ERL_USE_PLPLOT is ON by default (with cairomm)
install_open3d_archlinux       # deps from pacman (qhull/abseil/MKL) + nanoflann from AUR

# Optional AUR extra: vedo (python visualization). Non-fatal.
aur_install python-vedo || log "python-vedo AUR build failed (optional visualization dep); continuing"

log "Arch Linux setup complete. Configure the workspace with:"
echo "    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j\$(nproc)"
