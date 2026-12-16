#!/usr/bin/env sh
# Run the integration tests: the real scripts, under BusyBox, in a throwaway
# alpine container (the same base as the image). Needs Docker.
#   tests/run-integration.sh            # all of tests/integration
#   tests/run-integration.sh -f prune   # extra arguments go to bats
# The files go in through a tar stream rather than a bind mount, so it works
# with any Docker host, including ones that cannot see this folder.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE="${IMAGE:-alpine:3.25}"
tar -C "$ROOT" -cf - entrypoint.sh scripts tests | docker run -i --rm "$IMAGE" sh -c \
  'mkdir /src && tar -xf - -C /src && apk add --no-cache bats grep >/dev/null && bats "$@" /src/tests/integration' sh "$@"
