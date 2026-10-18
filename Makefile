###############################################
#
# Makefile — zigtty
#
# `make validate` is the pre-commit gate; `make build` is the entry point.
#
###############################################

.DEFAULT_GOAL := all

.PHONY: all validate build cli dist run linux linux-arm windows windows-arm targets test format lint docs tag clean

# ---------------------------------------------
# Configuration
# ---------------------------------------------

# The style guide the linter reads: the `styleguide` submodule, or any
# checkout of it (`make lint STYLEGUIDE=../styleguide`).
STYLEGUIDE ?= styleguide

# The released version, read from build.zig.zon (the source of truth).
VERSION := $(shell sed -n -E 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' build.zig.zon)

# ---------------------------------------------
# Primary workflows
# ---------------------------------------------

# Build, format, and test.
all: build format test
	@echo "done"

# Full pre-commit gate: clean, format, lint, build, then test.
validate: clean format lint build test
	@echo "validate done"

# ---------------------------------------------
# Build
# ---------------------------------------------

# Build the library and the demo CLI.
build:
	zig build

# Build only the demo CLI, zig-out/bin/zigtty.
cli:
	zig build cli

# Build optimized for release.
dist:
	zig build --release=fast

# Build and run the demo CLI: your shell on a pseudo-terminal. Pass a command
# with `make run ARGS="-- top"`.
run:
	zig build run -- $(ARGS)

# ---------------------------------------------
# Cross-compilation
# ---------------------------------------------

# Cross-compile. A cross build overwrites zig-out/bin; rebuild natively after.
linux:
	zig build -Dtarget=x86_64-linux

linux-arm:
	zig build -Dtarget=aarch64-linux

windows:
	zig build -Dtarget=x86_64-windows

windows-arm:
	zig build -Dtarget=aarch64-windows

# List every target Zig can build for.
targets:
	zig targets

# ---------------------------------------------
# Test
# ---------------------------------------------

# Run the unit test suite.
test:
	zig build test --summary all

# ---------------------------------------------
# Format & lint
# ---------------------------------------------

# Format the Zig sources. Named explicitly: `/bin/sh` has no `**`, and a
# bare `zig fmt .` would reach into the fetched packages under zig-pkg/.
format:
	zig fmt build.zig build.zig.zon src cli

# The files the linters see. Neither linter has an exclude option, so they are
# handed a list; without it they lint `zig-pkg/`. Add new source roots here.
LINT_FILES := build.zig $(shell find src cli -name '*.zig')

# Lint the Zig sources. Warnings are errors.
lint:
	zlintpre $(LINT_FILES)
	@printf '%s\n' $(LINT_FILES) | zlint -c $(STYLEGUIDE) -S

# ---------------------------------------------
# Documentation
# ---------------------------------------------

# Build the API docs and serve them locally.
docs:
	zig build docs
	open "http://127.0.0.1:8080" &
	python3 -m http.server -b 127.0.0.1 8080 -d zig-out/docs

# ---------------------------------------------
# Release
# ---------------------------------------------

# Tag the build.zig.zon version (e.g. 1.0.0) and push it.
tag:
	@test -n "$(VERSION)" || { echo "❌ could not read .version from build.zig.zon"; exit 1; }
	git tag -a "$(VERSION)" -m "$(VERSION)"
	git push
	git push --tags

# ---------------------------------------------
# Environment
# ---------------------------------------------

# Open the working copy in SourceTree.
st:
	open -a SourceTree .

# Open the project in the editor.
open:
	code .

# Open the repository on GitHub.
github:
	open "https://github.com/mlavergn/zigtty"

# Clone a fresh working copy.
clone:
	git clone git@github.com:mlavergn/zigtty.git

# Start Claude Code here.
claude:
	claude

# ---------------------------------------------
# Housekeeping
# ---------------------------------------------

# Remove every build artifact.
clean:
	rm -rf .zig-cache
	rm -rf zig-out
