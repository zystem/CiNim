# ClusterFuzzLite (https://google.github.io/clusterfuzzlite/): the image that builds the fuzz targets of tests/fuzz/targets.nim for the workflows cflite_pr.yml and cflite_batch.yml.
# The builder is Google's (clang, libFuzzer and the sanitizers of the version that ClusterFuzzLite runs them with), pinned by digest. Nim is the one of the tests' image (tools/image/Dockerfile.test),
# copied from the same pinned image so that the compiler is one everywhere (Nim is one version in the project). The targets link zlib, OpenSSL (libcrypto) and, because nimgrpc does, a static nghttp2.
FROM ghcr.io/zystem/nim-upstream:2.4.0@sha256:90010b41fe07ef09c9f489062cf04e5b7cbbeeafb03d90058588deab46f2798c AS nim

FROM gcr.io/oss-fuzz-base/base-builder:ubuntu-24-04@sha256:5c9ca0aedf9137c79c36219a47904393c3a0dcfd9ac3ae0d6cefd47a69ce482b
COPY --from=nim /opt/nim /opt/nim
ENV PATH=/opt/nim/bin:$PATH
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates git curl cmake xz-utils zlib1g-dev libssl-dev \
 && rm -rf /var/lib/apt/lists/*
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# nghttp2 as a static archive where nimgrpc looks for it (1.61 or later is required): the same version and sum as tools/image/Dockerfile.test
# renovate: datasource=github-releases depName=nghttp2/nghttp2 extractVersion=^v(?<version>.+)$
ARG NGHTTP2_VERSION=1.71.0
ARG NGHTTP2_SHA256=c0f55121d88650e4b9227aec28cebaf664d2417ca60fe70be0f8d38829f52116
RUN set -eu; W=$(mktemp -d); \
    curl -fsSL -o "$W/nghttp2.tar.xz" "https://github.com/nghttp2/nghttp2/releases/download/v${NGHTTP2_VERSION}/nghttp2-${NGHTTP2_VERSION}.tar.xz"; \
    echo "${NGHTTP2_SHA256}  $W/nghttp2.tar.xz" | sha256sum -c -; \
    tar xJf "$W/nghttp2.tar.xz" -C "$W"; \
    cmake -S "$W/nghttp2-${NGHTTP2_VERSION}" -B "$W/b" -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX=/opt/nghttp2 >/dev/null; \
    cmake --build "$W/b" -j"$(nproc)" --target install >/dev/null; rm -rf "$W"; test -f /opt/nghttp2/lib/libnghttp2.a
# ClusterFuzzLite mounts the checked out repository over this directory (the WORKDIR), so what the image keeps of it is only the packages below
WORKDIR $SRC/CiNim
# the nimble packages, in the versions of cinim.lock, from the two files alone so that this layer is cached
COPY cinim.nimble cinim.lock ./
RUN nimble install -y --depsOnly --lockFile=cinim.lock
COPY . $SRC/CiNim
COPY .clusterfuzzlite/build.sh $SRC/build.sh
