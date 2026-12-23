# The digest pins the tag's multi-platform index; Docker pulls by digest
# alone, so update tag and digest together. Get the digest with either:
#   nix shell nixpkgs#crane -c crane digest elixir:1.20.4-otp-29
#   docker buildx imagetools inspect elixir:1.20.4-otp-29  (Digest: line)
FROM elixir:1.20.4-otp-29@sha256:c904ce753c35768c76a3be6f16428a83f8237ca0c402355b49bac99d74da2beb AS builder

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update \
    && apt-get install -y ca-certificates curl gnupg brotli \
    && mkdir -p /etc/apt/keyrings \
    && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
     | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
    && NODE_MAJOR=22 \
    && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_$NODE_MAJOR.x nodistro main" \
     | tee /etc/apt/sources.list.d/nodesource.list \
    && apt-get update \
    && apt-get install nodejs -y \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

RUN mix local.rebar --force && \
    mix local.hex --force

ENV MIX_ENV=prod
WORKDIR /opt/app/elixir

COPY elixir/mix.exs elixir/mix.lock ./
RUN mix deps.get --only $MIX_ENV

COPY elixir/config/$MIX_ENV.exs config/$MIX_ENV.exs
COPY elixir/config/config.exs config/config.exs
RUN mix deps.compile

COPY elixir/assets/package.json elixir/assets/package-lock.json ./assets/
RUN npm ci --prefix ./assets --progress=false --no-audit --loglevel=error

COPY elixir/assets assets
COPY elixir/priv/static priv/static
RUN mix assets.deploy

COPY elixir/lib lib
COPY elixir/priv/repo/migrations priv/repo/migrations
COPY elixir/priv/gettext priv/gettext
COPY grafana/dashboards ../grafana/dashboards
COPY VERSION ../VERSION
COPY NOTICE LICENSE ../
# The commit shown next to the version: a full commit hash, optionally with
# -dirty. .git stays outside the build context, so without this argument the
# version shows "unknown"; an invalid value fails the build. Declared this
# late so that a new commit keeps the layers above cached.
ARG TESLAMATE_REVISION
RUN mix compile

COPY elixir/config/runtime.exs config/runtime.exs
RUN mix release --path /opt/built

# Read-only here: --chmod on the final COPY would also apply to the directory
# it creates and lock out the runtime user.
COPY --chmod=444 NOTICE LICENSE /opt/legal/

########################################################################

FROM debian:trixie-slim AS app

ENV LANG=C.UTF-8 \
    SRTM_CACHE=/opt/app/.srtm_cache \
    HOME=/opt/app

# Anyone who reaches the Erlang distribution and knows the cookie can run code
# in TeslaMate. Only commands inside the container use it (bin/teslamate rpc),
# so the node and epmd, its name server, listen on loopback. The node is named
# after localhost, as clients connect to the address the name resolves to and
# the container's hostname resolves to another one. Set here and not in
# entrypoint.sh, which `docker compose exec` does not run. nix/module.nix sets
# the same values for NixOS.
ENV RELEASE_NODE=teslamate@localhost \
    ERL_EPMD_ADDRESS=127.0.0.1 \
    ERL_AFLAGS="-kernel inet_dist_use_interface {127,0,0,1}"

WORKDIR $HOME

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        libodbc2 \
        libsctp1 \
        libssl3t64 \
        libstdc++6 \
        tini \
        tzdata \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 --system nonroot \
    && useradd  --uid 10000 --system --gid nonroot --home-dir /home/nonroot --shell /sbin/nologin nonroot \
    && chown -R nonroot:nonroot .

COPY --from=builder /opt/legal/ /usr/share/doc/teslamate/

USER nonroot:nonroot
COPY --chown=nonroot:nonroot --chmod=555 entrypoint.sh /
COPY --from=builder --chown=nonroot:nonroot --chmod=555 /opt/built .
RUN mkdir $SRTM_CACHE

EXPOSE 4000

ENTRYPOINT ["tini", "--", "/bin/dash", "/entrypoint.sh"]
CMD ["bin/teslamate", "start"]
