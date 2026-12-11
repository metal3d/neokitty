PREFIX ?= $(HOME)/.local
BIN    := bin/neokitty-shim

.PHONY: all build install fmt test changelog clean

all: build

build:
	go build -trimpath -ldflags "-s -w" -o $(BIN) ./cmd/neokitty-shim

install: build
	install -Dm755 $(BIN) $(PREFIX)/bin/neokitty-shim

fmt:
	gofmt -w ./cmd
	stylua lua plugin

test:
	go vet ./...
	go test ./...
	nvim --headless --clean -u tests/minimal.lua -c "lua require('tests.run')" -c "qa!"

# Regenerate CHANGELOG.md from the conventional commits (needs git-cliff).
changelog:
	git cliff --config cliff.toml --output CHANGELOG.md

clean:
	rm -rf bin
