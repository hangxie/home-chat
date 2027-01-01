ARG GO_VERSION=1.26
ARG BINARY_SOURCE=build
FROM golang:${GO_VERSION}-alpine AS build
ENV GOTOOLCHAIN=local

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/home-chat ./cmd/home-chat

# Release builds use the exact executable tested in the Git checkout.
FROM scratch AS prebuilt
ARG TARGETARCH
COPY home-chat-linux-${TARGETARCH} /out/home-chat

FROM ${BINARY_SOURCE} AS binary

FROM alpine:3.23

RUN apk add --no-cache ca-certificates ffmpeg \
    && adduser -D -H -u 10001 home-chat

COPY --from=binary /out/home-chat /usr/local/bin/home-chat

USER home-chat
EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD addr="${VCHAT_LISTEN_ADDR:-:8080}"; host="${addr%:*}"; \
        case "$host" in ""|0.0.0.0) host=127.0.0.1 ;; "[::]") host="[::1]" ;; esac; \
        wget -qO- "http://$host:${addr##*:}/health" >/dev/null 2>&1 || exit 1

ENTRYPOINT ["/usr/local/bin/home-chat"]
