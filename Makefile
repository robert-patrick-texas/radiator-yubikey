# radiator-yubikey: the common commands. AGENTS.md says when to run which, and the
# guide's Testing section (docs/guide.md) what each one covers.
#
#   make check                          the scenarios and shellcheck, for every change
#   make test SCENARIOS="add verify"    some scenarios
#   make labs RADIATOR_PACKAGES=DIR     the labs with real Radiator, at once; LABS="..." for some
#   make docs                           yubikey-db-guide.html from docs/guide.md
#   make deb                            the package and the stamped install.sh, in dist/,
#                                       from a clean git tree

SCENARIOS ?=
RADIATOR_PACKAGES ?=
LABS ?=
SHELLCHECK ?= shellcheck
# shellcheck -x on the scripts, 8 at once (for check and shellcheck)
SHELLCHECK_ALL = printf '%s\n' *.sh tests/*.sh tests/radiator/*.sh packaging/build-deb.sh docs/build-guide.sh \
	| xargs -P8 -n1 $(SHELLCHECK) -x

.PHONY: help check test shellcheck labs docs deb

help: ## list the targets
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/^([a-z]+):.*## /\1\t/' | expand -t 12

# check runs shellcheck beside the scenarios, and shows its result after theirs.
check: ## what every change runs: the scenarios and shellcheck at once, about 10 seconds
	@log=$$(mktemp) || exit 2; \
	{ $(SHELLCHECK_ALL); } >"$$log" 2>&1 & sc=$$!; \
	tests/run-tests.sh $(SCENARIOS); t=$$?; \
	wait $$sc; s=$$?; cat "$$log"; rm -f "$$log"; \
	if [ $$s -eq 0 ]; then echo "shellcheck: passed"; else echo "shellcheck: failed (see above)"; fi; \
	[ $$t -eq 0 ] && [ $$s -eq 0 ]

test: ## tests/run-tests.sh, every scenario or SCENARIOS="add verify"; JOBS=N at once (default: 2 for each processor, 4 to 16)
	tests/run-tests.sh $(SCENARIOS)

shellcheck: ## shellcheck -x on the scripts, 8 at once; SHELLCHECK=FILE for another shellcheck
	$(SHELLCHECK_ALL)

labs: ## the labs with real Radiator, at once: RADIATOR_PACKAGES=DIR, and LABS="turnkey turnkey2" for some
	@test -n "$(RADIATOR_PACKAGES)" || { echo "make labs: set RADIATOR_PACKAGES to the folder with the Radiator packages" >&2; exit 2; }
	tests/radiator/run.sh "$(RADIATOR_PACKAGES)" $(LABS)

docs: ## yubikey-db-guide.html from docs/guide.md
	docs/build-guide.sh

deb: ## the package and the stamped install.sh, in dist/, from a clean git tree
	@s=$$(git status --porcelain) && test -z "$$s" || { echo "make deb: stopped: changed or untracked files (see git status). To build anyway: packaging/build-deb.sh dist" >&2; exit 2; }
	packaging/build-deb.sh dist
