#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# macOS (Apple Silicon or Intel). Run after cloning the repository:
#
#     bash scripts/setup_macos.bash
#
# Homebrew installs into its own (user-owned) prefix without sudo; sudo is used only to
# install Open3D into /usr/local (a root-owned system prefix on CMake's default search
# path, so find_package(Open3D) finds it with no extra flags). Set SETUP_NPROC to cap
# build parallelism. Set SETUP_OPEN3D_PREFIX to change where Open3D is installed (default
# /usr/local). Set SETUP_BREW_ONLY=1 to install only the Homebrew packages and exit
# (handy for CI / quick validation without the long Open3D source build).
#
# macOS specifics vs. the Linux scripts:
#   * Packages come from Homebrew. Everything the core workspace needs has a formula
#     except Open3D, which is built from source (like the Linux scripts) — Homebrew
#     has no open3d formula. qhull ships the Qhull::qhullcpp target erl needs, and
#     nanoflann / plplot / cairomm are all in homebrew-core (no AUR-style extras).
#   * There is no Intel MKL on Apple: the erl CMake defaults to ERL_USE_APPLE_BLAS=ON
#     and ERL_USE_INTEL_MKL=OFF on APPLE, using the system Accelerate framework for
#     BLAS. LAPACKE's header still comes from the `lapack` formula (Accelerate omits
#     lapacke.h). Nothing to register with a linker cache.
#   * libomp and lapack are keg-only; the erl OpenMP/LAPACK CMake config looks for them
#     under Homebrew's opt dir (e.g. /opt/homebrew/opt/libomp on Apple Silicon,
#     /usr/local/opt/... on Intel), so just installing the formulae is enough.
#   * Builds with the system clang (Xcode Command Line Tools) + libomp for OpenMP.

set -euo pipefail
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )"

# --------------------------------------------------------------------------- #
# config (kept in sync with setup_common.bash — not sourced here because that
# file's helpers assume apt/Linux, e.g. `nproc`, which macOS lacks)
# --------------------------------------------------------------------------- #

OPEN3D_COMMIT="1e7b174"                                   # pinned Open3D revision
NPROC="${SETUP_NPROC:-$(sysctl -n hw.ncpu)}"             # override with SETUP_NPROC
OPEN3D_PREFIX="${SETUP_OPEN3D_PREFIX:-/usr/local}"      # Open3D install prefix (on CMake's default search path)

log() { echo -e "\n\033[1;34m==> $*\033[0m"; }

# --------------------------------------------------------------------------- #
# Homebrew helpers
# --------------------------------------------------------------------------- #

# Ensure the Xcode Command Line Tools (clang, git, make headers) are present.
ensure_clt() {
    if xcode-select -p >/dev/null 2>&1; then
        log "Xcode Command Line Tools already installed"
        return
    fi
    log "Installing Xcode Command Line Tools (a GUI dialog will pop up)"
    xcode-select --install || true
    log "Re-run this script once the Command Line Tools finish installing."
    exit 1
}

# Ensure Homebrew is installed and on PATH; export its shell environment.
ensure_brew() {
    if ! command -v brew >/dev/null 2>&1; then
        # Pick the standard prefix by CPU architecture, not by which path happens to
        # exist: on a fresh machine neither brew binary is present yet, and the
        # installer places brew under /opt/homebrew on Apple Silicon vs /usr/local on
        # Intel. Choosing by `uname -m` keeps brew_bin correct after a fresh install.
        local brew_bin=/usr/local/bin/brew                             # Intel
        [ "$(uname -m)" = "arm64" ] && brew_bin=/opt/homebrew/bin/brew  # Apple Silicon
        if [ ! -x "${brew_bin}" ]; then
            log "Installing Homebrew"
            /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        fi
        eval "$("${brew_bin}" shellenv)"
    else
        eval "$(brew shellenv)"
    fi
    log "Using Homebrew at $(brew --prefix)"
}

brew_install() {
    # --quiet keeps the (very long) formula list readable; brew is a no-op for
    # packages already present, so this is safe to re-run.
    log "Installing Homebrew dependencies"
    brew install --quiet "$@"
}

# Build/runtime dependencies for the core workspace + Open3D. Mirrors the pacman /
# apt lists, minus MKL (Apple uses Accelerate) and the plplot python stubs.
install_base_brew() {
    brew_install \
        cmake ccache pkgconf wget \
        python \
        lapack libomp eigen \
        fmt boost nlohmann-json opencv \
        yaml-cpp pybind11 googletest jsoncpp libzip cairomm \
        abseil qhull nanoflann plplot \
        tbb assimp glew glfw \
        jpeg-turbo openssl@3 curl
    # git/clang come with macOS + the Command Line Tools, so they are not listed here.
    # nanoflann is header-only; qhull ships the Qhull::qhullcpp and Qhull::qhull_r CMake
    # targets erl needs. The last row (jpeg-turbo/glew/glfw/openssl@3/curl) lets the Open3D
    # build below consume Homebrew for those instead of building them from source; libpng
    # and zlib are deliberately NOT listed — Open3D needs its own zlib (with the minizip
    # unzip.h that ExtractZIP.cpp requires), so those two are built from source.
}

# --------------------------------------------------------------------------- #
# Open3D (no Homebrew formula — build the pinned revision from source)
# --------------------------------------------------------------------------- #

install_open3d_macos() {
    # Skip if Open3D is already installed into the prefix from a previous run.
    if ls "${OPEN3D_PREFIX}"/lib/cmake/Open3D*/Open3DConfig.cmake >/dev/null 2>&1; then
        log "Open3D already installed at ${OPEN3D_PREFIX}; skipping source build"
        return
    fi
    log "Building Open3D @ ${OPEN3D_COMMIT} with $(clang --version | head -1) (this is the long step)"
    local d; d="$(mktemp -d)"
    (
        cd "${d}"
        git clone https://github.com/isl-org/Open3D.git
        cd Open3D
        git checkout "${OPEN3D_COMMIT}"
        # Drop Open3D's default -Werror: recent clang raises new warnings that the
        # pinned (older) Open3D was not clean against, and -Werror would make them
        # fatal. Idempotent.
        sed -i '' 's/ -Werror//g' cmake/Open3DShowAndAbortOnWarning.cmake

        # Open3D vendors zlib v1.2.13, whose zutil.h still guards its classic-Mac path
        # with `defined(MACOS) || defined(TARGET_OS_MAC)`. On any modern macOS
        # TARGET_OS_MAC is defined to 1, so that arm fires and does
        # `#define fdopen(fd,mode) NULL`, which then collides with the SDK's real
        # fdopen() declaration in <stdio.h> and aborts the zlib build. zlib is pulled by
        # an ExternalProject at build time (not present to patch up-front), so splice an
        # extra step into its existing PATCH_COMMAND chain that neutralises the
        # TARGET_OS_MAC arm (leaving `#if defined(MACOS) || 0`, false on modern macOS;
        # the later `#ifdef __APPLE__` still sets OS_CODE 19). The COMMAND runs in zlib's
        # SOURCE_DIR, where zutil.h lives.
        perl -0pi -e 's{(0001-patch-zlib-to-enable-unzip\.patch)}{$1\n    COMMAND       sed -i.bak -e "s/defined(TARGET_OS_MAC)/0/" zutil.h}' \
            3rdparty/zlib/zlib.cmake

        # Same classic-Mac misdetection in Open3D's vendored libpng v1.6.37: pngpriv.h
        # guards `#include <fp.h>` (a classic Mac OS header that no longer exists) with a
        # condition ending in `|| defined(TARGET_OS_MAC)`, which is 1 on modern macOS, so
        # the build fails with "'fp.h' file not found" instead of using <math.h>. libpng's
        # ExternalProject has no PATCH_COMMAND of its own, so add one (it runs in libpng's
        # SOURCE_DIR, where pngpriv.h lives) that neutralises the TARGET_OS_MAC arm.
        perl -0pi -e 's{(UPDATE_COMMAND "")}{$1\n    PATCH_COMMAND sed -i.bak -e "s/defined(TARGET_OS_MAC)/0/" pngpriv.h}' \
            3rdparty/libpng/libpng.cmake

        # Very recent Apple clang / libc++ (clang 21 in the current Command Line Tools)
        # no longer pulls some standard headers in transitively — the same tightening the
        # Arch script handles for libstdc++ 15. Add the includes Open3D's own sources rely
        # on but omit: <cstdint> for the fixed-width ints in SmallVector.h, and
        # <memory>/<functional> for the std::shared_ptr/std::function in Renderer.h. Both
        # are guarded (idempotent) and harmless if the toolchain already provides them.
        grep -q '#include <cstdint>' cpp/open3d/core/SmallVector.h || \
            perl -0pi -e 's{#include <cstring>}{#include <cstring>\n#include <cstdint>}' \
                cpp/open3d/core/SmallVector.h
        grep -q '#include <memory>' cpp/open3d/visualization/rendering/Renderer.h || \
            perl -0pi -e 's{#include "open3d/visualization/rendering/RendererHandle.h"}{#include "open3d/visualization/rendering/RendererHandle.h"\n\n#include <functional>\n#include <memory>}' \
                cpp/open3d/visualization/rendering/Renderer.h

        # Open3D's vendored PoissonRecon writes `for( ... ; i<A.rows ; ... )` in
        # SparseMatrix.inl, using the member function `rows` without calling it. clang 21
        # rejects this ("reference to non-static member function must be called"); older
        # compilers accepted it. PoissonRecon is a header-only ExternalProject (no
        # PATCH_COMMAND), so add one that rewrites `A.rows<blank>` -> `A.rows()` (the only
        # two spots where `rows` is used uncalled). It runs in the project SOURCE_DIR, where
        # Src/SparseMatrix.inl lives. The sed expression must contain no ';' or space: those
        # are CMake list separators / argument breaks inside an ExternalProject COMMAND, so
        # [[:blank:]] stands in for the space and is consumed by the replacement.
        perl -0pi -e 's{(UPDATE_COMMAND "")}{$1\n    PATCH_COMMAND sed -i.bak -e "s/A.rows[[:blank:]]/A.rows()/g" Src/SparseMatrix.inl}' \
            3rdparty/possionrecon/possionrecon.cmake

        # CMake >= 4.0 rejects the pre-3.5 cmake_minimum_required in some bundled
        # 3rd-party projects; this env var supplies a floor (honored by CMake >= 3.31).
        export CMAKE_POLICY_VERSION_MINIMUM=3.5
        # Let pkg-config see Homebrew's keg-only curl (for USE_SYSTEM_CURL) and point CMake
        # at Homebrew's openssl (its libcrypto supplies the MD5_* used by Open3D below).
        ssl_prefix="$(brew --prefix openssl@3)"
        export PKG_CONFIG_PATH="$(brew --prefix curl)/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
        export OPENSSL_ROOT_DIR="${ssl_prefix}"

        # Reuse Homebrew libraries instead of Open3D's vendored copies, matching the
        # versions the erl_* packages link against. Notes specific to this config:
        #   * BUILD_GUI=OFF skips the filament-based GUI (a large prebuilt download) and
        #     imgui. erl only uses Open3D's classic Visualizer / DrawGeometries and the
        #     tensor RaycastingScene, all of which are still built without the GUI.
        #   * USE_SYSTEM_PNG=OFF: Open3D must build its own zlib, whose Open3D patch adds
        #     the minizip unzip.h that cpp/open3d/utility/ExtractZIP.cpp includes (Homebrew
        #     zlib lacks it, and Homebrew's minizip is the incompatible minizip-ng API).
        #     Both zlib and libpng thus build from source (patched for macOS above).
        #   * Open3D 0.19 wires its bundled curl to boringssl and only creates the OpenSSL
        #     crypto link target when curl is built from source; with USE_SYSTEM_CURL the
        #     MD5_* symbols in Download.cpp are left undefined. Linking Homebrew's libcrypto
        #     into libOpen3D resolves them without dragging in the boringssl source build.
        cmake -S . -B build \
            -DBUILD_SHARED_LIBS=ON -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="${OPEN3D_PREFIX}" \
            -DUSE_SYSTEM_FMT=ON -DUSE_SYSTEM_GOOGLETEST=ON -DUSE_SYSTEM_JSONCPP=ON \
            -DUSE_SYSTEM_NANOFLANN=ON -DUSE_SYSTEM_PYBIND11=ON -DUSE_SYSTEM_QHULLCPP=ON \
            -DUSE_SYSTEM_EIGEN3=ON -DUSE_SYSTEM_TBB=ON -DUSE_SYSTEM_ASSIMP=ON \
            -DUSE_SYSTEM_JPEG=ON -DUSE_SYSTEM_GLEW=ON -DUSE_SYSTEM_GLFW=ON \
            -DUSE_SYSTEM_PNG=OFF -DUSE_SYSTEM_CURL=ON -DUSE_SYSTEM_OPENSSL=ON \
            -DCMAKE_SHARED_LINKER_FLAGS="-L${ssl_prefix}/lib -lcrypto" \
            -DBUILD_GUI=OFF \
            -DBUILD_PYTHON_MODULE=OFF -DBUILD_EXAMPLES=OFF \
            -DBUILD_UNIT_TESTS=OFF -DBUILD_BENCHMARKS=OFF
        cmake --build build -j"${NPROC}"
        # /usr/local is root-owned, so the install needs sudo (a user-writable override
        # prefix installs without it). find_package(Open3D) then locates it there by
        # default — /usr/local is on CMake's default search path (CMAKE_SYSTEM_PREFIX_PATH).
        if [ -w "${OPEN3D_PREFIX}" ]; then
            cmake --install build
        else
            sudo cmake --install build
        fi
    )
    rm -rf "${d}"
}

# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #

ensure_clt
ensure_brew
install_base_brew

if [ -n "${SETUP_BREW_ONLY:-}" ]; then
    log "SETUP_BREW_ONLY set — Homebrew packages installed, skipping the Open3D source build."
    exit 0
fi

install_open3d_macos

log "macOS setup complete. Configure the workspace with:"
echo "    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build -j\$(sysctl -n hw.ncpu)"
echo ""
echo "Open3D was installed to ${OPEN3D_PREFIX}; find_package(Open3D) locates it there by"
echo "default (it is on CMake's search path), so no -DCMAKE_PREFIX_PATH is needed."
echo "On Apple the CMake defaults to Accelerate (ERL_USE_APPLE_BLAS=ON, ERL_USE_INTEL_MKL=OFF)."
echo "For the Python packages, follow README.md 'Option 3' (pip install -r requirements.txt)."
