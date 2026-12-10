PREFIX ?= $(HOME)/.local
BIN    := bin/neokitty-shim

.PHONY: all build install fmt test clean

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
	nvim --headless --clean -u tests/minimal.lua -c "lua require('tests.run')" -c "qa!"

clean:
	rm -rf bin
