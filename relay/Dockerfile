# syntax=docker/dockerfile:1
FROM --platform=$BUILDPLATFORM golang:1.25-alpine AS build
ARG TARGETOS
ARG TARGETARCH
ARG RELAY_VERSION=""
WORKDIR /src
COPY go.mod go.sum *.go ./
COPY cmd/ ./cmd/
RUN if [ -n "$RELAY_VERSION" ]; then set -- -ldflags "-X quietdesk/relay.ServerVersion=$RELAY_VERSION"; fi \
    && CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath -buildvcs=false "$@" -o /quietdesk-relay ./cmd/quietdesk-relay

FROM alpine:3.23
ARG RELAY_VERSION=""
LABEL org.opencontainers.image.source="https://github.com/nXiaoK/QuietDesk" \
      org.opencontainers.image.version="$RELAY_VERSION"
RUN apk add --no-cache openssl ca-certificates \
    && addgroup -S -g 65532 relay \
    && adduser -S -D -H -u 65532 -G relay relay \
    && mkdir -p /var/lib/quietdesk-relay /etc/quietdesk-relay \
    && chown relay:relay /var/lib/quietdesk-relay /etc/quietdesk-relay \
    && chmod 700 /var/lib/quietdesk-relay /etc/quietdesk-relay
COPY --from=build /quietdesk-relay /usr/local/bin/quietdesk-relay
COPY --chmod=755 docker/provision.sh /usr/local/bin/provision-relay
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/relay-entrypoint
USER 65532:65532
EXPOSE 7443/tcp 7443/udp 7444/udp
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD wget -q -T 3 -O /dev/null http://127.0.0.1:9091/healthz || exit 1
ENTRYPOINT ["/usr/local/bin/relay-entrypoint"]
CMD []
