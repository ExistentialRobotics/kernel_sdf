#!/usr/bin/env bash
#
# Install the core (non-ROS) build dependencies for the kernel_sdf workspace on
# macOS (Apple Silicon or Intel). Run after cloning the repository:
#
#     bash scripts/setup_macos.bash
#
# No sudo is used: Homebrew installs into its own prefix. Set SETUP_NPROC to cap
# build parallelism. Set SETUP_BREW_ONLY=1 to install only the Homebrew packages
# and exit (handy for CI / quick validation without the long Open3D source build).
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
        # Pick the standard prefix for the current arch so `brew` is found after install.
        local brew_bin=/opt/homebrew/bin/brew            # Apple Silicon
        [ -x "${brew_bin}" ] || brew_bin=/usr/local/bin/brew   # Intel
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
        tbb assimp glew glfw
    # git/curl/clang come with macOS + the Command Line Tools, so they are not
    # listed here. nanoflann is header-only; qhull ships the Qhull::qhullcpp and
    # Qhull::qhull_r CMake targets erl needs.
}

# --------------------------------------------------------------------------- #
# Open3D (no Homebrew formula — build the pinned revision from source)
# --------------------------------------------------------------------------- #

install_open3d_macos() {
    # Skip if Open3D is already discoverable by CMake from a previous build here.
    if ls "$(brew --prefix)"/lib/cmake/Open3D*/Open3DConfig.cmake >/dev/null 2>&1 \
       || ls /usr/local/lib/cmake/Open3D*/Open3DConfig.cmake >/dev/null 2>&1; then
        log "Open3D already installed; skipping source build"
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
        # CMake >= 4.0 rejects the pre-3.5 cmake_minimum_required in some bundled
        # 3rd-party projects; this env var supplies a floor (honored by CMake >= 3.31).
        export CMAKE_POLICY_VERSION_MINIMUM=3.5
        # Reuse the Homebrew-provided libraries instead of Open3D's vendored copies,
        # matching the versions the erl_* packages link against.
        cmake -S . -B build \
            -DBUILD_SHARED_LIBS=ON -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="$(brew --prefix)" \
            -DUSE_SYSTEM_FMT=ON -DUSE_SYSTEM_GOOGLETEST=ON -DUSE_SYSTEM_JSONCPP=ON \
            -DUSE_SYSTEM_NANOFLANN=ON -DUSE_SYSTEM_PYBIND11=ON -DUSE_SYSTEM_QHULLCPP=ON \
            -DUSE_SYSTEM_EIGEN3=ON -DUSE_SYSTEM_TBB=ON -DUSE_SYSTEM_ASSIMP=ON \
            -DBUILD_PYTHON_MODULE=OFF -DBUILD_EXAMPLES=OFF \
            -DBUILD_UNIT_TESTS=OFF -DBUILD_BENCHMARKS=OFF
        cmake --build build -j"${NPROC}"
        cmake --install build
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
echo "On Apple the CMake defaults to Accelerate (ERL_USE_APPLE_BLAS=ON, ERL_USE_INTEL_MKL=OFF)."
echo "For the Python packages, follow README.md 'Option 3' (pip install -r requirements.txt)."
