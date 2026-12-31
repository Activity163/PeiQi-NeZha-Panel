# syntax=docker/dockerfile:1
# Multi-stage build: compile the lean Dashboard as a fully static binary,
# with the trimmed admin frontend, the Lotus user frontend, Swagger docs and
# GeoIP data embedded by go:embed. The runtime layer is the official Nezha
# image matching the source baseline, with only /dashboard/app replaced.
FROM golang:1.26.6-bookworm AS build

WORKDIR /src

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*

COPY go.mod go.sum ./
RUN go mod download

COPY . .

ARG VERSION=dev

# The official runtime is BusyBox-only (no libc), so the cgo SQLite build must
# be statically linked. Inject singleton.Version so admin /api/v1/setting
# reports the image release instead of the default "debug".
RUN CGO_ENABLED=1 go build -tags go_json -trimpath \
        -ldflags "-linkmode external -extldflags -static -X github.com/nezhahq/nezha/service/singleton.Version=${VERSION}" \
        -o /out/nezha-dashboard ./cmd/dashboard

FROM ghcr.io/nezhahq/nezha:v2.12.1 AS runtime

LABEL org.opencontainers.image.title="PeiQi NeZha Panel Lean"
LABEL org.opencontainers.image.description="Lean Nezha monitoring dashboard with trimmed admin frontend and Lotus user frontend"
LABEL org.opencontainers.image.source="https://github.com/Activity163/PeiQi-NeZha-Panel"
LABEL org.opencontainers.image.url="https://github.com/Activity163/PeiQi-NeZha-Panel"
LABEL org.opencontainers.image.licenses="WTFPL"

# Executable bit from the build stage is preserved. The official entrypoint
# (/entrypoint.sh) fixes resolv.conf and execs /dashboard/app.
COPY --from=build /out/nezha-dashboard /dashboard/app