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
# Use Clang for large MoonBit-generated C translation units in release builds.
RUN --network=none MOON_CC=clang moon -C moonhub_server build --target native --release --deny-warn \
    . cmd/moonhub-diff-worker

# Runner and controller images compile only their standalone entry point.
FROM base AS runner-build
COPY . .
RUN --network=none mkdir -p /out \
    && cc -std=c11 -O2 -Wall -Wextra -Werror moonhub_runner_runtime/runner/step-launcher.c -o /out/moonhub-runner-step \
    && MOON_CC=clang moon -C moonhub_runner build --target native --release --deny-warn cmd/moonhub-runner

# Offline Linux runtime checks use the same dependency base as the runner.
FROM base AS action-runtime-check
WORKDIR /opt/moonhub-actions
COPY moonhub_runner_runtime/runner/actions/*.mjs ./
CMD ["node", "--test", "runtime.test.mjs"]

FROM base AS runner-environment
LABEL io.moonhub.runner.environment="debian-12"
RUN groupadd --gid 10001 runner \
    && useradd --uid 10001 --gid runner --create-home runner \
    && mkdir /workspace && chown runner:runner /workspace
ENV PATH="/opt/moon/bin:/usr/local/bin:/usr/bin:/bin"
USER 10001:10001
WORKDIR /workspace

FROM runner-environment AS runner
COPY --from=runner-build /src/_build/native/release/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe /usr/local/bin/moonhub-runner
COPY --from=runner-build /out/moonhub-runner-step /usr/local/bin/moonhub-runner-step
COPY --from=base /opt/moonhub-actions/node_modules /usr/local/lib/moonhub/actions/node_modules
COPY moonhub_runner_runtime/runner/actions/*.mjs /usr/local/lib/moonhub/actions/

COPY LICENSE /usr/share/doc/moonhub/LICENSE
COPY LICENSE /usr/share/doc/moonhub/rabbita-LICENSE
ENTRYPOINT ["/usr/local/bin/moonhub-runner", "execute"]

COPY scripts/managed-image-acceptance.cjs /usr/local/lib/moonhub/acceptance/managed-image.cjs

FROM runner AS runner-selfhost

FROM base AS provider
RUN groupadd --gid 10001 provider \
    && useradd --uid 10001 --gid provider --create-home provider \
    && mkdir -p /var/lib/moonhub/provider \
    && chown provider:provider /var/lib/moonhub/provider
COPY --from=build /src/_build/native/release/build/hackwaly/moonhub_server/moonhub_server.exe /usr/local/bin/moonhub
COPY LICENSE /usr/share/doc/moonhub/LICENSE
COPY LICENSE /usr/share/doc/moonhub/rabbita-LICENSE
COPY --chmod=755 deploy/provider-entrypoint.sh /usr/local/bin/moonhub-provider-entrypoint
WORKDIR /var/lib/moonhub/provider
ENTRYPOINT ["/usr/local/bin/moonhub-provider-entrypoint"]

# Standalone Docker controller. ASG users additionally supply AWS CLI.
FROM base AS runner-controller
COPY --from=runner-build /src/_build/native/release/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe /usr/local/bin/moonhub-runner
COPY LICENSE /usr/share/doc/moonhub/LICENSE
WORKDIR /var/lib/moonhub-runner
ENTRYPOINT ["/usr/local/bin/moonhub-runner", "run"]

FROM base AS runtime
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
# The git service user needs to read the schema files and S3 bridge. Preserve
# traversal on the bridge's directories and keep its scripts non-executable.
RUN chmod -R a+rX /app/db \
    && chmod a+rx /app /app/moonhub_server /app/moonhub_server/storage /app/moonhub_server/storage/s3 \
    && chmod a+r /app/moonhub_server/storage/s3/*.mjs
COPY deploy/postgres-client.cjs /app/deploy/postgres-client.cjs
COPY --from=base /opt/moonhub-deploy/node_modules /app/deploy/node_modules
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
