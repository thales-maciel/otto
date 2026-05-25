package main

// otto fraud-detection API server. Loads the precomputed model and serves
// /ready + /fraud-score. Configuration via args or env:
//   args:  server [model.bin] [port]
//   env:   OTTO_MODEL, OTTO_PORT

import otto "../../src"
import "core:fmt"
import "core:os"
import "core:strconv"

main :: proc() {
	model_path := getenv_or("OTTO_MODEL", "model.bin")
	port_str := getenv_or("OTTO_PORT", "8080")
	if len(os.args) > 1 {
		model_path = os.args[1]
	}
	if len(os.args) > 2 {
		port_str = os.args[2]
	}
	port, pok := strconv.parse_int(port_str)
	if !pok || port <= 0 || port > 65535 {
		fmt.eprintfln("invalid port: %s", port_str)
		os.exit(1)
	}
	workers, _ := strconv.parse_int(getenv_or("OTTO_WORKERS", "4"))
	if workers < 1 {
		workers = 1
	}

	m, ok := otto.model_open(model_path)
	if !ok {
		fmt.eprintfln("error: cannot open model %s", model_path)
		os.exit(1)
	}
	fmt.printfln(
		"otto: model %s (%d vectors, %d nodes), %d workers, listening on :%d",
		model_path,
		m.n_total,
		m.n_nodes,
		workers,
		port,
	)

	s := otto.server_make(&m)
	otto.server_run(&s, u16(port), workers)
}

getenv_or :: proc(key, dflt: string) -> string {
	if v, ok := os.lookup_env(key, context.allocator); ok {
		return v
	}
	return dflt
}
