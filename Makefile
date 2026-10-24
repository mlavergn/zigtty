###############################################
#
# Makefile — zigtty
#
# `make validate` is the pre-commit gate; `make build` is the entry point.
#
###############################################

# Optional include to extend the makefile targets
-include ../styleguide/Makefile.in

.DEFAULT_GOAL := all

.PHONY: all build cli dist run linux linux-arm windows windows-arm targets test docs tag clean

# ---------------------------------------------
# Configuration
# ---------------------------------------------

# The released version, read from build.zig.zon (the source of truth).
VERSION := $(shell sed -n -E 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' build.zig.zon)

# ---------------------------------------------
# Primary workflows
# ---------------------------------------------

# Build, format, and test.
all: build format test
	@echo "done"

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
