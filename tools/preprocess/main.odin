package main

// Build-time tool: parse the (decompressed) references JSON and serialize the
// search index to a binary model file.
//
//   gzip -dc resources/references.json.gz | ... is not used here; instead the
//   Makefile/Dockerfile decompress to a file. Usage:
//     preprocess <references.json> <model.bin>

import otto "../../src"
import "core:fmt"
import "core:os"
import "core:time"

main :: proc() {
	args := os.args
	if len(args) < 3 {
		fmt.eprintln("usage: preprocess <references.json> <model.bin>")
		os.exit(1)
	}
	in_path, out_path := args[1], args[2]

	data, rerr := os.read_entire_file_from_path(in_path, context.allocator)
	if rerr != nil {
		fmt.eprintfln("error: cannot read %s: %v", in_path, rerr)
		os.exit(1)
	}
	defer delete(data)

	t0 := time.now()
	vecs, fraud, pok := otto.parse_references(string(data))
	if !pok {
		fmt.eprintln("error: failed to parse references")
		os.exit(1)
	}
	defer delete(vecs)
	defer delete(fraud)
	fmt.printfln("parsed %d references in %v", len(vecs), time.since(t0))

	t1 := time.now()
	m, mok := otto.model_build(vecs, fraud)
	if !mok {
		fmt.eprintln("error: failed to build model")
		os.exit(1)
	}
	defer otto.model_free(&m)
	fmt.printfln("built index in %v", time.since(t1))

	if werr := os.write_entire_file(out_path, m.backing); werr != nil {
		fmt.eprintfln("error: cannot write %s: %v", out_path, werr)
		os.exit(1)
	}
	fmt.printfln(
		"wrote %s: %d vectors, %d KD nodes, %.1f MB",
		out_path,
		m.n_total,
		m.n_nodes,
		f64(len(m.backing)) / (1024 * 1024),
	)
}
