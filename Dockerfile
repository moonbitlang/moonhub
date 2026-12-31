ARG MOONHUB_BASE_IMAGE=moonhub-base:local
FROM ${MOONHUB_BASE_IMAGE} AS base
# The dependency base's minimal PATH excludes administration tools needed below.
ENV PATH="/opt/moon/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
RUN --network=none command -v groupadd && command -v useradd && command -v usermod && command -v gosu

FROM base AS assets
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
COPY moonhub_server/web/spa/ moonhub_server/web/spa/
COPY moonhub_shared_types/ moonhub_shared_types/
COPY moonhub_domain/ moonhub_domain/
COPY moonhub_diff_protocol/ moonhub_diff_protocol/
COPY moonhub_server/web/client/ moonhub_server/web/client/
COPY js/ js/
WORKDIR /src/js
RUN --network=none npm run build

FROM base AS build
COPY . .
COPY --from=assets /src/assets/ /src/assets/
# Use parallel Clang sharding and a persistent BuildKit target-dir cache for release builds.
RUN --network=none --mount=type=cache,id=moonhub-server-build,target=/cache/moonhub-build,sharing=locked \
    install -m 755 /src/deploy/parallel-clang.py "$(dirname "$(command -v ar)")/parallel-clang" \
    && MOON_CC=parallel-clang moon -C moonhub_server build --target native --release --deny-warn --target-dir /cache/moonhub-build \
    . cmd/moonhub-diff-worker \
    && install -D -m 755 /cache/moonhub-build/native/release/build/hackwaly/moonhub_server/moonhub_server.exe \
      /src/_build/native/release/build/hackwaly/moonhub_server/moonhub_server.exe \
    && install -D -m 755 /cache/moonhub-build/native/release/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe \
      /src/_build/native/release/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe

# Build the ASG controller executable for the production deployment.
FROM base AS runner-build
COPY . .
RUN --network=none --mount=type=cache,id=moonhub-runner-build,target=/cache/moonhub-runner-build,sharing=locked \
    MOON_CC=clang moon -C moonhub_runner build --target native --release --deny-warn --target-dir /cache/moonhub-runner-build cmd/moonhub-runner \
    && install -D -m 755 /cache/moonhub-runner-build/native/release/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe \
      /src/_build/native/release/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe

# Offline Linux runtime checks use the same dependency base as the runner.
FROM base AS action-runtime-check
WORKDIR /opt/moonhub-actions
COPY moonhub_runner_runtime/runner/actions/*.mjs ./
CMD ["node", "--test", "runtime.test.mjs"]

FROM base AS runner-controller
COPY --from=runner-build /src/_build/native/release/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe /usr/local/bin/moonhub-runner
COPY LICENSE /usr/share/doc/moonhub/LICENSE
WORKDIR /var/lib/moonhub-runner
ENTRYPOINT ["/usr/local/bin/moonhub-runner", "run"]

# Only the Web and SSH runtime needs merge-tree with an explicit merge base.
FROM base AS server-git
WORKDIR /build/git
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libcurl4-openssl-dev libexpat1-dev libpcre2-dev
COPY deploy/install-server-git.sh /build/git/
RUN sh install-server-git.sh download
RUN --network=none sh install-server-git.sh install

FROM base AS runtime
COPY --from=server-git /opt/moonhub-git /opt/moonhub-git
RUN --network=none --mount=type=bind,source=deploy/install-server-git.sh,target=/tmp/install-server-git.sh \
    sh /tmp/install-server-git.sh activate
RUN groupadd --gid 10001 git \
    && useradd --uid 10001 --gid git --create-home --shell /bin/sh git \
    && usermod --password '*' git \
    && chown root:root /home/git
COPY --from=build /src/_build/native/release/build/hackwaly/moonhub_server/moonhub_server.exe /usr/local/bin/moonhub
COPY --from=build /src/_build/native/release/build/hackwaly/moonhub_server/cmd/moonhub-diff-worker/moonhub-diff-worker.exe /usr/local/bin/moonhub-diff-worker
COPY --from=assets /src/assets/ /app/assets/
COPY LICENSE /usr/share/doc/moonhub/rabbita-LICENSE
COPY LICENSE /usr/share/doc/moonhub/LICENSE
COPY db/ /app/db/
COPY moonhub_server/storage/s3/*.mjs /app/moonhub_server/storage/s3/
COPY --from=base /opt/moonhub-storage/node_modules /app/moonhub_server/storage/s3/node_modules
COPY --chmod=644 deploy/postgres-client.cjs deploy/pr-sha-inventory.cjs /app/deploy/
COPY --chmod=644 scripts/pr-sha-refs.py /app/scripts/
COPY --from=base /opt/moonhub-deploy/node_modules /app/deploy/node_modules
# The git service user needs to read schema, S3 bridge and release helper scripts.
# Preserve directory traversal while keeping helper scripts non-executable.
RUN chmod -R a+rX /app/db \
    && chmod a+rx /app /app/deploy /app/scripts /app/moonhub_server /app/moonhub_server/storage /app/moonhub_server/storage/s3 \
    && chmod a+r /app/moonhub_server/storage/s3/*.mjs
COPY deploy/sshd_config /etc/ssh/moonhub_sshd_config
COPY --chmod=755 deploy/entrypoint.sh /usr/local/bin/moonhub-entrypoint
COPY --chmod=755 deploy/import-ssh.sh /usr/local/bin/moonhub-import-ssh
COPY --chmod=755 deploy/hooks/pre-receive /usr/local/lib/moonhub/hooks/pre-receive
COPY --chmod=755 deploy/hooks/reference-transaction /usr/local/lib/moonhub/hooks/reference-transaction
ENV MOONHUB_POSTGRES_CONFIG=/run/moonhub/postgres.json \
    MOONHUB_REPO_ROOT=/data/repos \
    MOONHUB_SSH_IMPORT_ROOT=/run/moonhub/ssh-import \
    MAIL_OUTBOX_DIR=/data/mail_outbox
WORKDIR /app
EXPOSE 8080 2222
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/moonhub-entrypoint"]
CMD ["web"]
