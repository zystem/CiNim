# The soak harness (NFR-013) as an image, to run the 72 h soak in a cluster next to another host (tools/soak/run72.sh; the Buildbot worker image copies its toolchain, docs/deployment.md).
# glibc, not musl: the AddressSanitizer variant needs it. Build with tools/image/kaniko-build.sh (DOCKERFILE=tools/soak/Dockerfile TARGETS=-:cinim-soak).
# The TLS keys are made at build time and are test keys only (tools/grpc/gen_tls.sh, into build/soak-certs).
FROM ghcr.io/zystem/nim-upstream:2.4.0@sha256:90010b41fe07ef09c9f489062cf04e5b7cbbeeafb03d90058588deab46f2798c
RUN apt-get update && apt-get install -y --no-install-recommends libsodium-dev git ca-certificates procps curl xz-utils cmake build-essential openssl zlib1g-dev iproute2 \
    && rm -rf /var/lib/apt/lists/*
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# nghttp2 as a static archive where nimgrpc looks for it (1.61 or later)
# renovate: datasource=github-releases depName=nghttp2/nghttp2 extractVersion=^v(?<version>.+)$
ARG NGHTTP2_VERSION=1.71.0
# the SHA-256 of that tarball (GitHub shows it for the release asset): a new version needs a new sum, and a build that has the old one stops at the check
ARG NGHTTP2_SHA256=c0f55121d88650e4b9227aec28cebaf664d2417ca60fe70be0f8d38829f52116
RUN set -eu; W=$(mktemp -d); \
    curl -fsSL -o "$W/nghttp2.tar.xz" "https://github.com/nghttp2/nghttp2/releases/download/v${NGHTTP2_VERSION}/nghttp2-${NGHTTP2_VERSION}.tar.xz"; \
    echo "${NGHTTP2_SHA256}  $W/nghttp2.tar.xz" | sha256sum -c -; \
    tar xJf "$W/nghttp2.tar.xz" -C "$W"; \
    cmake -S "$W/nghttp2-${NGHTTP2_VERSION}" -B "$W/b" -DENABLE_LIB_ONLY=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX=/opt/nghttp2 >/dev/null; \
    cmake --build "$W/b" -j"$(nproc)" --target install >/dev/null; rm -rf "$W"
WORKDIR /cinim
COPY cinim.nimble cinim.lock /cinim/
RUN nimble install -y --depsOnly --lockFile=cinim.lock
COPY . /cinim
# the keys are test keys made here, and the step Pod of the pipeline runs as a user that is not root (the ordinary profile): they must be readable by anyone
RUN mkdir -p build && sh tools/grpc/gen_tls.sh build/soak-certs 30 && chmod -R a+rX build/soak-certs \
    && nim c -d:release --hints:off --warnings:off -o:build/soak tools/soak/soak.nim \
    && nim c -d:sanitize --passC:-fsanitize=address --passL:-fsanitize=address --passC:-fno-omit-frame-pointer --hints:off --warnings:off \
         -o:build/soak-san tools/soak/soak.nim
# the output directory is a volume; FOREGROUND=1 keeps the launcher alive for as long as both runs (release and ASan) last
ENV FOREGROUND=1
ENTRYPOINT ["/cinim/tools/soak/run72.sh"]
CMD ["/out", "72"]
