package main

// Microbenchmark for the search hot path (excludes HTTP + JSON). Loads a model
// and times many random queries, reporting latency percentiles. Use it to
// gauge Phase 1 vs Phase 2 and to verify the distance kernel vectorizes.
//
//   bench [model.bin] [n_queries]

import otto "../../src"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:time"

rng_next :: proc(s: ^u64) -> u64 {
	x := s^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	s^ = x
	return x
}

random_query :: proc(s: ^u64) -> otto.QVec {
	q: otto.QVec
	for i in 0 ..< otto.N_DIMS {
		q[i] = i16(rng_next(s) % 10001)
	}
	q[9] = (rng_next(s) & 1) == 1 ? 10000 : 0
	q[10] = (rng_next(s) & 1) == 1 ? 10000 : 0
	q[11] = (rng_next(s) & 1) == 1 ? 10000 : 0
	if (rng_next(s) & 1) == 1 {
		q[5] = -10000
		q[6] = -10000
	}
	return q
}

main :: proc() {
	path := len(os.args) > 1 ? os.args[1] : "/tmp/model.bin"
	n := len(os.args) > 2 ? parse_int(os.args[2], 100_000) : 100_000

	m, ok := otto.model_open(path)
	if !ok {
		fmt.eprintfln("error: cannot open model %s", path)
		os.exit(1)
	}
	defer otto.model_free(&m)
	fmt.printfln("model: %d vectors", m.n_total)

	times := make([]f64, n)
	defer delete(times)
	state: u64 = 0x243F6A8885A308D3
	sink: f32 = 0

	// warmup
	for _ in 0 ..< 1000 {
		q := random_query(&state)
		sink += otto.search(&m, &q)
	}

	for i in 0 ..< n {
		q := random_query(&state)
		t0 := time.tick_now()
		s := otto.search(&m, &q)
		times[i] = f64(time.tick_since(t0)) / f64(time.Microsecond)
		sink += s
	}

	slice.sort(times)
	mean := 0.0
	for v in times do mean += v
	mean /= f64(n)
	fmt.printfln("queries: %d   (sink=%v)", n, sink)
	fmt.printfln("  mean : %8.1f us", mean)
	fmt.printfln("  p50  : %8.1f us", times[n / 2])
	fmt.printfln("  p90  : %8.1f us", times[n * 90 / 100])
	fmt.printfln("  p99  : %8.1f us", times[n * 99 / 100])
	fmt.printfln("  max  : %8.1f us", times[n - 1])
}

parse_int :: proc(s: string, dflt: int) -> int {
	v := 0
	for c in s {
		if c < '0' || c > '9' do return dflt
		v = v * 10 + int(c - '0')
	}
	return v == 0 ? dflt : v
}
