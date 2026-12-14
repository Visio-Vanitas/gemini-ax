BIN      := probe/axprobe
CLI      := cli/gemini-ax
PREFIX   ?= $(HOME)/.local/bin

.PHONY: build build-probe build-cli install clean controls json test

build: build-probe build-cli

build-probe:
	cd probe && swiftc -O axprobe.swift -o axprobe

build-cli:
	cd cli && swiftc -O gemini-ax.swift -o gemini-ax

install: build-cli
	@mkdir -p $(PREFIX)
	cp $(CLI) $(PREFIX)/gemini-ax
	@echo "installed: $(PREFIX)/gemini-ax"

controls: build-probe
	./$(BIN) controls

json: build-probe
	./$(BIN) controls --json > docs/controls.json
	@echo "wrote docs/controls.json"

test: build-cli
	@echo "--- state ---"
	./$(CLI) state
	@echo "--- list (count) ---"
	./$(CLI) list | python3 -c 'import sys,json;d=json.load(sys.stdin);print(len(d["conversations"]),"conversations")'

clean:
	rm -f $(BIN) $(CLI)
