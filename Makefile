# radiator-yubikey: the common commands. AGENTS.md says when to run which, and the
# guide's Testing section (docs/guide.md) what each one covers.
#
#   make check                          the scenarios (in a container), shellcheck and lint,
#                                       for every change
#   make test SCENARIOS="add verify"    some scenarios, in the container
#   make lint                           ruff and ty on yubikey-turnkey
#   make labs RADIATOR_PACKAGES=DIR     the labs with real Radiator, at once; LABS="..." for some
#   make docs                           yubikey-db-guide.html from docs/guide.md, with the
#                                       versions from versions.env
#   make deb                            the package and the stamped install.sh, in dist/,
#                                       from a clean git tree
#   make notes                          VERSION's release notes, from CHANGELOG.md, with the
#                                       versions table

SCENARIOS ?=
RADIATOR_PACKAGES ?=
LABS ?=
SHELLCHECK ?= shellcheck
# shellcheck -x on the scripts, 8 at once (for check and shellcheck)
SHELLCHECK_ALL = printf '%s\n' *.sh yubikey-update tests/*.sh tests/radiator/*.sh packaging/*.sh docs/build-guide.sh docs/versions-table.sh \
	| xargs -P8 -n1 $(SHELLCHECK) -x
# A version from versions.env, the one place for them: $(call version,RUFF)
version = $(shell sed -n 's/^$(1)=//p' versions.env)
PYTHON := $(call version,PYTHON)
UBUNTU_PYTHON := $(call version,UBUNTU_PYTHON)
RUFF ?= uvx ruff@$(call version,RUFF)
TY ?= uvx ty@$(call version,TY)
# ruff and ty on yubikey-turnkey, which runs on PYTHON (versions.env) or later:
# ruff for PYTHON, and ty for PYTHON and for UBUNTU_PYTHON, which lacks some
# modules of the oldest. ruff also checks for type hints on each function (ANN), and for a
# docstring in Google style on each one not inside another function (D). All
# three run, and it fails if any finds a fault (for check and lint).
LINT_ALL = $(RUFF) check --no-cache --target-version py$(subst .,,$(PYTHON)) --extend-select ANN,D \
	--config 'lint.pydocstyle.convention = "google"' yubikey-turnkey; r=$$?; \
	$(TY) check --python-version $(PYTHON) yubikey-turnkey; y=$$?; \
	$(TY) check --python-version $(UBUNTU_PYTHON) yubikey-turnkey && [ $$r -eq 0 ] && [ $$y -eq 0 ]

.PHONY: help check test shellcheck lint labs docs deb notes

help: ## list the targets
	@grep -E '^[a-z]+:.*## ' $(MAKEFILE_LIST) | sed -E 's/^([a-z]+):.*## /\1\t/' | expand -t 12

# check runs shellcheck and lint beside the scenarios, and shows their results
# after theirs (lint's output only when it fails).
check: ## what every change runs: the scenarios (in a container: needs Docker), shellcheck and lint at once, about 15 seconds
	@log=$$(mktemp) && lintlog=$$(mktemp) || exit 2; \
	{ $(SHELLCHECK_ALL); } >"$$log" 2>&1 & sc=$$!; \
	{ $(LINT_ALL); } >"$$lintlog" 2>&1 & lt=$$!; \
	tests/in-docker.sh $(SCENARIOS); t=$$?; \
	wait $$sc; s=$$?; wait $$lt; l=$$?; cat "$$log"; rm -f "$$log"; \
	if [ $$s -eq 0 ]; then echo "shellcheck: passed"; else echo "shellcheck: failed (see above)"; fi; \
	if [ $$l -eq 0 ]; then echo "lint: passed"; else cat "$$lintlog"; echo "lint: failed (see above)"; fi; \
	rm -f "$$lintlog"; \
	[ $$t -eq 0 ] && [ $$s -eq 0 ] && [ $$l -eq 0 ]

test: ## the scenarios in a container (tests/in-docker.sh), every one or SCENARIOS="add verify"; JOBS=N at once (default: 2 for each processor, 4 to 16)
	tests/in-docker.sh $(SCENARIOS)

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

notes: ## VERSION's release notes: its CHANGELOG section, each paragraph on one line, then the versions table
	@awk -v version="$$(cat VERSION)" -f packaging/release-notes.awk CHANGELOG.md && \
	printf '\n### Versions\n\n' && docs/versions-table.sh
