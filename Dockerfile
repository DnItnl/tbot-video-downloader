FROM erlang:28-slim AS build
ARG GLEAM_VERSION=1.19.2
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl rebar3 \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
      amd64) arch=x86_64 ;; \
      arm64) arch=aarch64 ;; \
      *) exit 1 ;; \
    esac; \
    asset="gleam-v${GLEAM_VERSION}-${arch}-unknown-linux-musl.tar.gz"; \
    url="https://github.com/gleam-lang/gleam/releases/download/v${GLEAM_VERSION}/${asset}"; \
    cd /tmp; \
    curl -fsSLO "$url"; \
    curl -fsSLO "$url.sha256"; \
    sha256sum -c "$asset.sha256"; \
    tar -xzf "$asset" -C /usr/local/bin gleam; \
    rm "$asset" "$asset.sha256"
WORKDIR /build
COPY gleam.toml manifest.toml ./
RUN gleam deps download
COPY src/ src/
RUN gleam export erlang-shipment

FROM erlang:28-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates coreutils ffmpeg findutils yt-dlp \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 1000 --user-group --create-home app \
    && install -d -o app -g app /app/downloads
WORKDIR /app
COPY --from=build /build/build/erlang-shipment/ ./
ENV HEALTH_PORT=7860 DOWNLOAD_DIR=/app/downloads
EXPOSE 7860
USER app
ENTRYPOINT ["/app/entrypoint.sh", "run"]
