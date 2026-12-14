BIN := probe/axprobe

.PHONY: build clean controls json

build:
	cd probe && swiftc -O axprobe.swift -o axprobe

controls: build
	./$(BIN) controls

json: build
	./$(BIN) controls --json > docs/controls.json
	@echo "wrote docs/controls.json"

clean:
	rm -f $(BIN)
