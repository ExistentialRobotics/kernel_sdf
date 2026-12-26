# Kernel-SDF (RA-L 2026) - core C++ library on Ubuntu 24.04, CPU only, with a headless demo.
#
# This is a small alternative to the ROS images of scripts/build_docker_ros*.bash: it builds only the
# non-ROS mapping program that the paper's Replica and Cow & Lady experiments can be run with
# (test_bayesian_hilbert_gp_sdf_mapping_3d) and adds a script that scores its output.
#
#   git submodule update --init            # the packages in src/ are submodules
#   docker build -t kernel_sdf:demo .      # BuildKit; add --build-arg JOBS=8 to build faster
#   docker run --rm kernel_sdf:demo        # short check that the program works, no data needed
#   docker run --rm -e SCENES=room0 -v <data>:/data:ro -v <out>:/out kernel_sdf:demo   # comparison with the paper
#
# <data> holds Replica in the layout described in docker/README.md; <out> must be writable by uid 1000.
# Settings (environment): SCENES, FRAMES, STRIDE, NOISE, FINAL, FLUSH (see docker/run_demo.sh).
FROM ubuntu:24.04

ARG JOBS=3
ENV DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 GOMP_SPINCOUNT=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils xvfb xauth libgl1-mesa-dri libgl1 libglx-mesa0 libegl1 \
        python3-pip python3-venv libgomp1 libx11-6 && \
    rm -rf /var/lib/apt/lists/*

# Open3D: setup_common.bash builds commit 1e7b174 from source, which is the tag v0.19.0. The release
# archive of that tag saves this long step; the script skips Open3D when it finds it in /usr/local.
# The bundled fmt, Eigen and GTest are removed so that the Ubuntu versions are used, as in the source build.
ARG OPEN3D_URL=https://github.com/isl-org/Open3D/releases/download/v0.19.0/open3d-devel-linux-x86_64-cxx11-abi-0.19.0.tar.xz
ARG OPEN3D_SHA256=2e525fd2afe7e80907d2b6e3c66b69e2ef1481dbceed5727b749a6e65cba5720
RUN curl -fsSL --retry 8 --retry-all-errors -C - -o /tmp/open3d.tar.xz "$OPEN3D_URL" && \
    echo "$OPEN3D_SHA256  /tmp/open3d.tar.xz" | sha256sum -c - && \
    tar -xJf /tmp/open3d.tar.xz -C /usr/local --strip-components=1 && \
    rm -rf /tmp/open3d.tar.xz /usr/local/include/open3d/3rdparty/fmt /usr/local/include/open3d/3rdparty/Eigen \
        /usr/local/lib/cmake/GTest /usr/local/lib/libgtest* /usr/local/lib/libgmock* && \
    ldconfig

# The dependencies, with the script of the repository.
COPY scripts /opt/kernel_sdf/scripts
RUN SETUP_NPROC=$JOBS bash /opt/kernel_sdf/scripts/setup_ubuntu_24.04.bash && rm -rf /var/lib/apt/lists/*

# Python packages of the scoring script.
RUN python3 -m venv /opt/venv && \
    /opt/venv/bin/pip install --no-cache-dir numpy==1.26.4 scipy==1.14.1 open3d-cpu==0.19.0

# What Open3D's own dependency script would have installed: the GL headers that its headers include, and libc++ for the
# rendering part of the release library. And rosbags, which reads the Cow and Lady bag without ROS.
RUN apt-get update && apt-get install -y --no-install-recommends libglu1-mesa-dev libgl-dev libc++1 libc++abi1 && \
    rm -rf /var/lib/apt/lists/* && \
    /opt/venv/bin/pip install --no-cache-dir rosbags==0.10.6

COPY CMakeLists.txt /opt/kernel_sdf/
COPY src /opt/kernel_sdf/src
RUN cmake -S /opt/kernel_sdf -B /opt/kernel_sdf/build -DCMAKE_BUILD_TYPE=Release -DERL_BUILD_PYTHON=OFF && \
    cmake --build /opt/kernel_sdf/build -j "$JOBS" --target test_bayesian_hilbert_gp_sdf_mapping_3d

# For docker/run_windowed.sh: a pointer movement ends the window loop of the program.
RUN apt-get update && apt-get install -y --no-install-recommends xdotool && rm -rf /var/lib/apt/lists/*

COPY docker /opt/kernel_sdf/docker
RUN if ! id -u 1000 >/dev/null 2>&1; then useradd -m -u 1000 demo; fi && mkdir -p /out && chown 1000 /out
USER 1000
ENV HOME=/tmp
WORKDIR /opt/kernel_sdf
CMD ["bash", "/opt/kernel_sdf/docker/run_demo.sh"]
