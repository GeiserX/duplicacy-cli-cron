# Pinned to 1.26: Go 1.27's linker cannot build this codebase for arm64.
# It first dies emitting DWARF for highwayhash's arm64 assembly
#   link: error: non-function sym .../highwayhash.zipperMerge t=SRODATA
#         passed to GetFuncDwarfAuxSyms
# and with -ldflags="-s -w" to skip DWARF it panics instead
#   panic: runtime error: index out of range [43315] with length 43315
# amd64 is unaffected either way. 1.26 builds both cleanly (v3.2.5.4).
# CI builds linux/arm64 on pull requests, so a bad bump goes red before merge --
# that is how the re-proposed bump (#26) was caught instead of breaking releases
# for four days the way #23 did.
#
# Do NOT expect this to clear itself. As of 2026-08-31 the bug is unreported:
# no golang/go issue mentions GetFuncDwarfAuxSyms and no Gerrit CL is in flight,
# so nothing upstream is coming. The linker guard is byte-identical in go1.25.0,
# go1.26.0 and go1.27.0, so 1.27 did not get stricter -- its DWARF caller now
# hands that guard a data symbol, which makes this a 1.27 regression. The
# highwayhash assembly is well-formed (GLOBL .zipperMerge(SB), 8, $48).
#
# Also note 1.27-alpine is a floating tag, so once #26 exists Dependabot proposes
# nothing new when a 1.27.x patch lands; #26 only re-tests when a push to main
# rebases it. Before unpinning, build arm64 against the candidate and read the
# result rather than trusting a green tick elsewhere.
#
# #26 was merged on 2026-09-02 with its arm64 job red, and every push to main
# failed to publish arm64 until this pin came back. Dependabot now ignores
# golang >= 1.27 (.github/dependabot.yml); lift that ignore together with this
# pin, and only after an arm64 build of the candidate has been read.
# 1.26.10 is the first 1.26 that distrusts the eight compromised eMudhra
# intermediates in crypto/x509 (revoked 2026-10-18; Go does not check
# revocation), so never build below it.
FROM golang:1.26.12-alpine AS builder
# Build duplicacy from source for consistent multi-arch support.
# The official pre-built ARM binary may panic with "unaligned 64-bit atomic
# operation" on 32-bit ARM; building from source with modern Go avoids this.
# See: https://pkg.go.dev/sync/atomic#pkg-note-BUG
RUN apk add --no-cache git
RUN git clone --depth 1 --branch v3.3.0 https://github.com/gilbertchen/duplicacy.git /build
WORKDIR /build
ARG TARGETARCH
ARG TARGETVARIANT
RUN CGO_ENABLED=0 go build -o /duplicacy ./duplicacy
# shoutrrr is built here too: its v0.8.0 release binary was linked with go1.21.0,
# which still trusts the eMudhra intermediates on every notification it sends.
RUN CGO_ENABLED=0 GOBIN=/ go install github.com/containrrr/shoutrrr/shoutrrr@v0.8.0

FROM alpine:3.25

ARG TARGETARCH

WORKDIR /config

# tzdata is REQUIRED for the TZ env var to have any effect. Without it musl
# silently falls back to UTC, so crond fires every schedule at UTC o'clock
# regardless of TZ -- backups then run hours away from when they were configured.
# ca-certificates-bundle 20261020 drops the compromised eMudhra intermediates
# from the system bundle that wget reads; the base image ships an older one,
# and the floor fails the build rather than ship it from a stale mirror.
# --no-cache fetches a fresh index on its own; a separate `apk update` would only
# leave a stale copy of it in /var/cache/apk inside the image.
RUN apk add --no-cache 'ca-certificates-bundle>=20261020-r0' \
    busybox-openrc \
    wget \
    tar \
    tzdata

COPY --from=builder /duplicacy /usr/local/bin/duplicacy
RUN chmod +x /usr/local/bin/duplicacy

COPY --from=builder /shoutrrr /usr/local/bin/shoutrrr

RUN mkdir -p /etc/periodic/15min /etc/periodic/hourly /etc/periodic/daily /etc/periodic/weekly /etc/periodic/monthly

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# The scripts ship in the image too. The executor and the weekly and monthly
# jobs fall back to this stall-guard.sh when /config has none, and the rest can
# be copied out of a running container instead of from a checkout:
#   docker exec duplicacy-cli-cron ls /usr/local/share/duplicacy-cli-cron
COPY scripts/ /usr/local/share/duplicacy-cli-cron/

CMD ["/entrypoint.sh"]
