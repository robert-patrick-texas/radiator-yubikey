# radiator-yubikey: the common commands. AGENTS.md says when to run which, and the
# guide's Testing section (docs/guide.md) what each one covers.
#
#   make check                          the scenarios, shellcheck and lint, for every change
#   make test SCENARIOS="add verify"    some scenarios
#   make lint                           ruff and ty on yubikey-turnkey
#   make labs RADIATOR_PACKAGES=DIR     the labs with real Radiator, at once; LABS="..." for some
#   make docs                           yubikey-db-guide.html from docs/guide.md
#   make deb                            the package and the stamped install.sh, in dist/,
#                                       from a clean git tree
#   make notes                          VERSION's release notes, from CHANGELOG.md

SCENARIOS ?=
RADIATOR_PACKAGES ?=
LABS ?=
SHELLCHECK ?= shellcheck
# shellcheck -x on the scripts, 8 at once (for check and shellcheck)
SHELLCHECK_ALL = printf '%s\n' *.sh tests/*.sh tests/radiator/*.sh packaging/build-deb.sh docs/build-guide.sh \
	| xargs -P8 -n1 $(SHELLCHECK) -x
RUFF ?= uvx ruff@0.17.8
TY ?= uvx ty@1.5.0
# ruff and ty on yubikey-turnkey, which runs on Python 3.11 or later: ruff for
# 3.11, and ty for 3.11 and for 3.14 (Ubuntu 26.04's), which lacks some modules
# of 3.11. ruff also checks for type hints on each function (ANN), and for a
# docstring in Google style on each one not inside another function (D). All
# three run, and it fails if any finds a fault (for check and lint).
LINT_ALL = $(RUFF) check --no-cache --target-version py311 --extend-select ANN,D \
	--config 'lint.pydocstyle.convention = "google"' yubikey-turnkey; r=$$?; \
	$(TY) check --python-version 3.11 yubikey-turnkey; y=$$?; \
	$(TY) check --python-version 3.14 yubikey-turnkey && [ $$r -eq 0 ] && [ $$y -eq 0 ]

.PHONY: help check test shellcheck lint labs docs deb notes

help: ## list the targets
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/^([a-z]+):.*## /\1\t/' | expand -t 12

# check runs shellcheck and lint beside the scenarios, and shows their results
# after theirs (lint's output only when it fails).
check: ## what every change runs: the scenarios, shellcheck and lint at once, about 10 seconds (22 with 4 processors)
	@log=$$(mktemp) && lintlog=$$(mktemp) || exit 2; \
	{ $(SHELLCHECK_ALL); } >"$$log" 2>&1 & sc=$$!; \
	{ $(LINT_ALL); } >"$$lintlog" 2>&1 & lt=$$!; \
	tests/run-tests.sh $(SCENARIOS); t=$$?; \
	wait $$sc; s=$$?; wait $$lt; l=$$?; cat "$$log"; rm -f "$$log"; \
	if [ $$s -eq 0 ]; then echo "shellcheck: passed"; else echo "shellcheck: failed (see above)"; fi; \
	if [ $$l -eq 0 ]; then echo "lint: passed"; else cat "$$lintlog"; echo "lint: failed (see above)"; fi; \
	rm -f "$$lintlog"; \
	[ $$t -eq 0 ] && [ $$s -eq 0 ] && [ $$l -eq 0 ]

test: ## tests/run-tests.sh, every scenario or SCENARIOS="add verify"; JOBS=N at once (default: 2 for each processor, 4 to 16)
	tests/run-tests.sh $(SCENARIOS)

shellcheck: ## shellcheck -x on the scripts, 8 at once; SHELLCHECK=FILE for another shellcheck
	$(SHELLCHECK_ALL)

lint: ## ruff and ty on yubikey-turnkey, through uvx; RUFF=CMD or TY=CMD for others
	$(LINT_ALL)

labs: ## the labs with real Radiator, at once: RADIATOR_PACKAGES=DIR, and LABS="turnkey turnkey2" for some
	@test -n "$(RADIATOR_PACKAGES)" || { echo "make labs: set RADIATOR_PACKAGES to the folder with the Radiator packages" >&2; exit 2; }
	tests/radiator/run.sh "$(RADIATOR_PACKAGES)" $(LABS)

docs: ## yubikey-db-guide.html from docs/guide.md
	docs/build-guide.sh

deb: ## the package and the stamped install.sh, in dist/, from a clean git tree
	@s=$$(git status --porcelain) && test -z "$$s" || { echo "make deb: stopped: changed or untracked files (see git status). To build anyway: packaging/build-deb.sh dist" >&2; exit 2; }
	packaging/build-deb.sh dist

notes: ## VERSION's release notes: its CHANGELOG section, each paragraph on one line
	@awk -v version="$$(cat VERSION)" -f packaging/release-notes.awk CHANGELOG.md
