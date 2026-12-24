SHELLCHECK := docker run --rm -v "$(CURDIR):/mnt:ro" koalaman/shellcheck:v0.12.0
RUFF       := docker run --rm -v "$(CURDIR):/repo:ro" -w /repo ghcr.io/astral-sh/ruff:0.17.8

.PHONY: test lint test-scripts upgrade-test clean

test: lint test-scripts ## Everything except the slow upgrade. Needs only Docker

lint:
	$(SHELLCHECK) scripts/*.sh tests/*.sh
	$(RUFF) check --no-cache .
	$(RUFF) format --no-cache --check .

test-scripts:
	tests/run.sh

upgrade-test: ## A genuine 22.04 to 24.04 upgrade in a container
	tests/full-upgrade.sh

clean:
	docker image rm -f linux-ops-scripts-test:22.04 linux-ops-scripts-test:24.04
