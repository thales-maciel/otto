package otto

import "core:testing"

// The reference dataset sample (100 vectors) is embedded at compile time.
@(private = "file")
REFS :: string(#load("testdata/example-references.json"))

@(private = "file")
rng_next :: proc(s: ^u64) -> u64 {
	x := s^
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	s^ = x
	return x
}

@(private = "file")
random_query :: proc(s: ^u64) -> QVec {
	q: QVec
	for i in 0 ..< N_DIMS {
		q[i] = i16(rng_next(s) % 10001)
	}
	q[9] = (rng_next(s) & 1) == 1 ? 10000 : 0
	q[10] = (rng_next(s) & 1) == 1 ? 10000 : 0
	q[11] = (rng_next(s) & 1) == 1 ? 10000 : 0
	if (rng_next(s) & 1) == 1 { 	// no history -> sentinels
		q[5] = -10000
		q[6] = -10000
	}
	return q
}

@(test)
test_references_parse :: proc(t: ^testing.T) {
	vecs, fraud, ok := parse_references(REFS)
	defer delete(vecs)
	defer delete(fraud)
	testing.expect(t, ok, "references should parse")
	testing.expectf(t, len(vecs) == 100, "got %d refs want 100", len(vecs))
	// first reference from the fixture: [0.01, 0.0833, ...] label legit
	testing.expectf(t, vecs[0][0] == 100, "ref0 dim0 got %d want 100", vecs[0][0])
	testing.expectf(t, vecs[0][1] == 833, "ref0 dim1 got %d want 833", vecs[0][1])
	testing.expect(t, vecs[0][5] == -10000 && vecs[0][6] == -10000, "ref0 sentinels")
	testing.expect(t, fraud[0] == 0, "ref0 is legit")
}

@(test)
test_search_matches_brute :: proc(t: ^testing.T) {
	vecs, fraud, ok := parse_references(REFS)
	defer delete(vecs)
	defer delete(fraud)
	testing.expect(t, ok, "references should parse")

	m, mok := model_build(vecs, fraud)
	defer model_free(&m)
	testing.expect(t, mok, "model build")

	testing.expectf(t, m.n_total == len(vecs), "model n_total %d want %d", m.n_total, len(vecs))
	testing.expect(t, m.n_nodes > 0, "model should have KD nodes")

	// Bucketed search must equal brute force for many random queries.
	state: u64 = 0x9E3779B97F4A7C15
	mismatch := 0
	for _ in 0 ..< 5000 {
		q := random_query(&state)
		if search(&m, &q) != brute_fraud_score(vecs, fraud, &q) {
			mismatch += 1
		}
	}
	testing.expectf(t, mismatch == 0, "%d/5000 search vs brute mismatches", mismatch)

	// Each reference, used as its own query, must also agree (self is nearest).
	for i in 0 ..< len(vecs) {
		q := vecs[i]
		testing.expectf(
			t,
			search(&m, &q) == brute_fraud_score(vecs, fraud, &q),
			"ref %d as query mismatches",
			i,
		)
	}
}
