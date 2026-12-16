# Development

## Building the image

```bash
docker build -t duplicacy-cli-cron .
```

The Docker Publish workflow builds `linux/amd64` and `linux/arm64` and pushes them to
`drumsergio/duplicacy-cli-cron` on Docker Hub.

## Tests

```bash
bats tests/                 # quick unit tests
tests/run-integration.sh    # the real scripts under BusyBox in alpine:3.25 (needs Docker)
shellcheck entrypoint.sh scripts/*.sh config/*.sh
```

The integration tests replace `duplicacy`, `shoutrrr`, `date` and `crond` with
stubs, so they run in a few seconds and touch no storage. CI also runs
`tests/stall-guard-test.sh` (about ten minutes) when the stall guard changes.

## Contributing

Contributions are welcome. [Open an issue](https://github.com/GeiserX/duplicacy-cli-cron/issues/new) or submit a pull request.

This project follows the [Contributor Covenant](http://contributor-covenant.org/version/2/1/) Code of Conduct.

## Maintainers

[@GeiserX](https://github.com/GeiserX)
