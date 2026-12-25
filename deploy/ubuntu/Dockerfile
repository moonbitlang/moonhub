FROM node:20-bookworm-slim@sha256:2cf067cfed83d5ea958367df9f966191a942351a2df77d6f0193e162b5febfc0 AS node20
FROM node:24-bookworm-slim@sha256:0e0ff40c39bc087845bfb27465a0df4ea419520094bc35842ff83dd8cbe6f9b6 AS action-dependencies
RUN node -p 'require("node:tls").rootCertificates.join("\n")' > /tmp/moonhub-apt-ca.pem
WORKDIR /opt/moonhub-actions
COPY moonhub_runner_runtime/runner/actions/package.json moonhub_runner_runtime/runner/actions/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund

# Build against the Ubuntu 24.04 guest userspace.
FROM ubuntu:24.04@sha256:c4a8d5503dfb2a3eb8ab5f807da5bc69a85730fb49b5cfca2330194ebcc41c7b AS native-build
# The minimal Ubuntu base has no CA bundle. Borrow one from the pinned Node
# image until Ubuntu installs its own; the Ubuntu archive keyring stays in use.
RUN --mount=type=bind,from=action-dependencies,source=/tmp/moonhub-apt-ca.pem,target=/run/moonhub-apt-ca.pem,ro \
    if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
        sed -i '/^URIs:/s|http://|https://|g' /etc/apt/sources.list.d/ubuntu.sources; \
    else \
        sed -i '/^deb /s|http://|https://|g' /etc/apt/sources.list; \
    fi \
    && printf '%s\n' 'Acquire::https::Timeout "30";' 'Acquire::Retries "3";' \
        'APT::Update::Error-Mode "any";' > /etc/apt/apt.conf.d/99moonhub-network \
    && for attempt in 1 2 3; do \
        if apt-get -o Acquire::https::CaInfo=/run/moonhub-apt-ca.pem update; then \
            if apt-get -o Acquire::https::CaInfo=/run/moonhub-apt-ca.pem install -y --no-install-recommends \
                ca-certificates curl git build-essential clang xxd xz-utils; then \
                break; \
            fi; \
        fi; \
        if [ "$attempt" -eq 3 ]; then exit 1; fi; \
        rm -rf /var/lib/apt/lists/*; \
        sleep 5; \
    done \
    && rm -rf /var/lib/apt/lists/*
COPY --from=action-dependencies /usr/local/bin/node /usr/local/bin/node
ENV PATH=/opt/moon/bin:/usr/local/bin:/usr/bin:/bin
ARG MOONBIT_VERSION=1.0.0-rc3+59b6157b9
ENV MOON_HOME=/opt/moon
COPY deploy/install-moonbit.sh /tmp/install-moonbit.sh
RUN sh /tmp/install-moonbit.sh "$MOONBIT_VERSION" && chmod -R a+rX /opt/moon
WORKDIR /src
COPY . .
RUN moon update && node scripts/resolve-dependencies.cjs
RUN MOON_CC=clang moon -C moonhub_runner build --target native --strip -j 1 --deny-warn cmd/moonhub-runner \
    && cc -std=c11 -O2 -Wall -Wextra -Werror moonhub_runner_runtime/runner/step-launcher.c -o /src/step-launcher

FROM scratch AS bundle
COPY --from=native-build /src/_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe /bin/moonhub-runner
COPY --from=native-build /src/step-launcher /bin/moonhub-runner-step
COPY --from=native-build /usr/bin/xxd /bin/xxd
COPY --from=node20 /usr/local/bin/node /node20/bin/node
COPY --from=action-dependencies /usr/local/bin/node /node24/bin/node
COPY --from=action-dependencies /usr/local/lib/node_modules/npm /npm
COPY --from=action-dependencies /opt/moonhub-actions/node_modules /actions/node_modules
COPY moonhub_runner_runtime/runner/actions/*.mjs /actions/
COPY deploy/ubuntu/ci-host.sh /ci-host.sh
COPY deploy/ubuntu/job-tools.sh /job-tools.sh
