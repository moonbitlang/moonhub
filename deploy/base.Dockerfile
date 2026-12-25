FROM node:20-bookworm-slim@sha256:2cf067cfed83d5ea958367df9f966191a942351a2df77d6f0193e162b5febfc0 AS action-node20

FROM node:24-bookworm-slim@sha256:0e0ff40c39bc087845bfb27465a0df4ea419520094bc35842ff83dd8cbe6f9b6

COPY --from=action-node20 /usr/local/bin/node /opt/actions/node20/bin/node

ARG MOONHUB_USE_CN_MIRRORS=0
ARG DEBIAN_MIRROR=http://mirrors.ustc.edu.cn/debian
ARG DEBIAN_SECURITY_MIRROR=http://mirrors.ustc.edu.cn/debian-security
ARG MOONBIT_VERSION=1.0.0-rc3+59b6157b9

COPY deploy/configure-apt.sh /tmp/configure-apt.sh
RUN sh /tmp/configure-apt.sh && rm /tmp/configure-apt.sh
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    bash ca-certificates tzdata curl wget git git-lfs gh openssh-client openssl rsync jq \
    build-essential clang clang-format clang-tidy lld llvm cmake ninja-build meson \
    pkg-config autoconf automake libtool libtool-bin bison flex ccache libssl-dev libssl3 zlib1g-dev \
    python3 python3-dev python3-pip python3-venv python-is-python3 \
    zip unzip tar gzip bzip2 xz-utils zstd xxd file patch diffutils findutils procps util-linux ripgrep \
    docker.io gosu openssh-server tini \
    && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*

ENV MOON_HOME=/opt/moon \
    PATH=/opt/moon/bin:/usr/local/bin:/usr/bin:/bin
COPY deploy/install-moonbit.sh /tmp/moonhub-install-moonbit.sh
RUN sh /tmp/moonhub-install-moonbit.sh "$MOONBIT_VERSION" \
    && rm /tmp/moonhub-install-moonbit.sh \
    && chmod -R a+rX /opt/moon

# Resolve and download module dependencies without copying application sources.
WORKDIR /src
COPY moon.work ./
COPY moonhub_server/moon.mod moonhub_server/moon.mod
COPY moonhub/moon.mod moonhub/moon.mod
COPY moonhub_shared_types/moon.mod moonhub_shared_types/moon.mod
COPY moonhub_domain/moon.mod moonhub_domain/moon.mod
COPY moonhub_api/moon.mod moonhub_api/moon.mod
COPY moonhub_diff_protocol/moon.mod moonhub_diff_protocol/moon.mod
COPY moonhub_io/moon.mod moonhub_io/moon.mod
COPY moonhub_runner/moon.mod moonhub_runner/moon.mod
COPY moonhub_runner_runtime/moon.mod moonhub_runner_runtime/moon.mod
COPY moonhub_runner_protocol/moon.mod moonhub_runner_protocol/moon.mod
COPY scripts/workspace-modules.cjs /src/scripts/workspace-modules.cjs
COPY scripts/resolve-dependencies.cjs /src/scripts/resolve-dependencies.cjs
RUN moon update && node scripts/resolve-dependencies.cjs

WORKDIR /src/js
COPY js/package.json js/package-lock.json ./
RUN npm ci --no-audit --no-fund
WORKDIR /opt/moonhub-actions
COPY moonhub_runner_runtime/runner/actions/package.json moonhub_runner_runtime/runner/actions/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund
WORKDIR /opt/moonhub-storage
COPY moonhub_server/storage/s3/package.json moonhub_server/storage/s3/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund
WORKDIR /opt/moonhub-deploy
COPY deploy/package.json deploy/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund
WORKDIR /src
# Final stages supply their own entrypoint; do not inherit Node's wrapper.
ENTRYPOINT []
CMD ["/bin/bash"]
