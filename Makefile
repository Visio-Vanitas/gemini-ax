BIN      := probe/axprobe
CLI      := cli/gemini-ax
MCP      := mcp/gemini-ax-mcp
PREFIX   ?= $(HOME)/.local/bin

.PHONY: build build-probe build-cli build-mcp install clean controls json test

build: build-probe build-cli build-mcp

build-probe:
	cd probe && swiftc -O axprobe.swift -o axprobe

build-cli:
	cd cli && swiftc -O gemini-ax.swift -o gemini-ax

build-mcp:
	cd mcp && swiftc -O gemini-ax-mcp.swift -o gemini-ax-mcp

install: build-cli build-mcp
	@mkdir -p $(PREFIX)
	cp $(CLI) $(PREFIX)/gemini-ax
	cp $(MCP) $(PREFIX)/gemini-ax-mcp
	@echo "installed: $(PREFIX)/gemini-ax"
	@echo "installed: $(PREFIX)/gemini-ax-mcp"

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
	rm -f $(BIN) $(CLI) $(MCP)
