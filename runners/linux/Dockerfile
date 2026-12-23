# Minimal ephemeral GitHub Actions runner image for Halide GPU test execution.
#
# Intentionally contains ONLY runtime libraries, ctest (from cmake), and the
# official GitHub Actions runner. No compilers, no LLVM, no vcpkg, no git,
# and no Python test stack are installed here: jobs download pre-built
# Halide_GPUTests bundles from GitHub Actions artifacts and run ctest.

FROM ubuntu:24.04

ARG DEBIAN_FRONTEND=noninteractive
ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f

# Minimal runtime dependencies:
# - ca-certificates, curl, tar, xz-utils: downloading & unpacking test bundles
# - cmake: provides ctest for running pre-built Halide_GPUTests suites
# - libgomp1: OpenMP runtime linked by apps/blur
# - libpng16-16t64, libjpeg-turbo8: image I/O libraries used by Halide tests
# - ocl-icd-libopencl1, libvulkan1: OpenCL & Vulkan ICD loaders (driver libs injected by NVIDIA Container Toolkit)
# - libicu74, libkrb5-3, liblttng-ust1t64, libssl3t64, zlib1g: .NET runtime deps for actions/runner on Ubuntu 24.04
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        cmake \
        curl \
        libgomp1 \
        libicu74 \
        libjpeg-turbo8 \
        libkrb5-3 \
        liblttng-ust1t64 \
        libpng16-16t64 \
        libssl3t64 \
        libvulkan1 \
        ocl-icd-libopencl1 \
        tar \
        xz-utils \
        zlib1g \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/OpenCL/vendors \
    && echo "libnvidia-opencl.so.1" > /etc/OpenCL/vendors/nvidia.icd

# Create an unprivileged runner user (without colliding with Ubuntu 24.04's default UID 1000 user).
RUN useradd --create-home --home-dir /home/runner --shell /bin/bash runner \
    && mkdir -p /home/runner/actions-runner \
    && chown -R runner:runner /home/runner

# Download and verify the official GitHub Actions runner release archive.
RUN curl --fail --show-error --location \
        "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
        --output /tmp/actions-runner.tar.gz \
    && echo "${RUNNER_SHA256}  /tmp/actions-runner.tar.gz" | sha256sum --check --strict - \
    && tar --extract --gzip --file=/tmp/actions-runner.tar.gz --directory=/home/runner/actions-runner \
    && rm -f /tmp/actions-runner.tar.gz \
    && chown -R runner:runner /home/runner/actions-runner

COPY --chown=runner:runner --chmod=0755 entrypoint.sh /home/runner/entrypoint.sh

USER runner
WORKDIR /home/runner/actions-runner

# Expose CUDA/OpenCL (compute), nvidia-smi/NVML (utility), and Vulkan (graphics) from host driver.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics

ENTRYPOINT ["/home/runner/entrypoint.sh"]
