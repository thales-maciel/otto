# otto — Rinha de Backend 2026 (Odin)
#
# Common tasks. Production builds target Haswell (the Mac Mini grading machine).

ODIN        ?= odin
ODINFLAGS   ?= -o:speed -no-bounds-check -disable-assert -microarch:haswell
RINHA       ?= rinha-de-backend-2026
REFS_GZ     := resources/references.json.gz
REFS_JSON   := /tmp/otto-references.json
MODEL       := /tmp/otto-model.bin
UPSTREAM    := https://github.com/zanfranceschi/rinha-de-backend-2026/raw/main/resources/references.json.gz

.PHONY: test build server tools preprocess data verify bench smoke image up down k6 bench-vm clean fmt

## run unit + property tests
test:
	$(ODIN) test src

## type-check without producing a binary
check:
	$(ODIN) check src -no-entry-point
	$(ODIN) check cmd/server

## build all binaries into bin/
build: server tools

server:
	@mkdir -p bin
	$(ODIN) build cmd/server -out:bin/otto-server $(ODINFLAGS)

tools:
	@mkdir -p bin
	$(ODIN) build tools/preprocess -out:bin/preprocess $(ODINFLAGS)
	$(ODIN) build tools/bench      -out:bin/bench      $(ODINFLAGS)
	$(ODIN) build tools/verify     -out:bin/verify     $(ODINFLAGS)

## ensure the reference dataset is present (copy from the local harness or fetch)
data: $(REFS_GZ)
$(REFS_GZ):
	@mkdir -p resources
	@if [ -f "$(RINHA)/resources/references.json.gz" ]; then \
		echo "copying references from $(RINHA)"; \
		cp "$(RINHA)/resources/references.json.gz" "$(REFS_GZ)"; \
	else \
		echo "downloading references from upstream"; \
		curl -sSL -o "$(REFS_GZ)" "$(UPSTREAM)"; \
	fi

## build the model file locally for bench/verify
preprocess: tools data
	gzip -dc $(REFS_GZ) > $(REFS_JSON)
	./bin/preprocess $(REFS_JSON) $(MODEL)
	@rm -f $(REFS_JSON)

## accuracy gate vs the contest truth (requires the local harness data)
verify: tools preprocess
	./bin/verify $(MODEL) $(RINHA)/test/test-data.json

## search microbenchmark
bench: tools preprocess
	./bin/bench $(MODEL) 100000

## build the docker image
image: data
	docker compose build

## bring the full stack (nginx + 2 api) up / down
up: data
	docker compose up --build -d

down:
	docker compose down

## run the contest k6 load test against the running stack (port 9999)
k6:
	cd $(RINHA) && k6 run test/test.js

## run the full load test inside an isolated banger microVM (no host pollution)
bench-vm:
	./scripts/bench-vm.sh

clean:
	rm -rf bin
	rm -f $(MODEL)
