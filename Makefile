# radiator-yubikey: the common commands. AGENTS.md says when to run which, and the
# guide's Testing section (docs/guide.md) what each one covers.
#
#   make check                          the scenarios and shellcheck, for every change
#   make test SCENARIOS="add verify"    some scenarios
#   make labs RADIATOR_PACKAGES=DIR     the labs with real Radiator; LABS="..." for some
#   make docs                           yubikey-db-guide.html from docs/guide.md
#   make deb                            the package and the stamped install.sh, in dist/,
#                                       from a clean git tree

SCENARIOS ?=
RADIATOR_PACKAGES ?=
LABS ?=
SHELLCHECK ?= shellcheck

.PHONY: help check test shellcheck labs docs deb

help: ## list the targets
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/^([a-z]+):.*## /\1\t/' | expand -t 12

check: test shellcheck ## what every change runs: the scenarios and shellcheck, about 35 seconds

test: ## tests/run-tests.sh, every scenario or SCENARIOS="add verify"; JOBS=N at once (default 4)
	tests/run-tests.sh $(SCENARIOS)

shellcheck: ## shellcheck -x on the scripts, 8 at once; SHELLCHECK=FILE for another shellcheck
	printf '%s\n' *.sh tests/*.sh tests/radiator/*.sh packaging/build-deb.sh docs/build-guide.sh \
		| xargs -P8 -n1 $(SHELLCHECK) -x

labs: ## the labs with real Radiator: RADIATOR_PACKAGES=DIR, and LABS="turnkey upgrade" for some
	@test -n "$(RADIATOR_PACKAGES)" || { echo "make labs: set RADIATOR_PACKAGES to the folder with the Radiator packages" >&2; exit 2; }
	tests/radiator/run.sh "$(RADIATOR_PACKAGES)" $(LABS)

docs: ## yubikey-db-guide.html from docs/guide.md
	docs/build-guide.sh

deb: ## the package and the stamped install.sh, in dist/, from a clean git tree
	@s=$$(git status --porcelain) && test -z "$$s" || { echo "make deb: stopped: changed or untracked files (see git status). To build anyway: packaging/build-deb.sh dist" >&2; exit 2; }
	packaging/build-deb.sh dist
