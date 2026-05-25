package otto

import "core:testing"

// Reproduces the two worked examples in DETECTION_RULES.md, end to end:
// timestamp parsing -> vectorization -> quantization.

@(test)
test_timeparse_basic :: proc(t: ^testing.T) {
	ts, ok := parse_iso8601("2026-03-11T18:45:53Z")
	testing.expect(t, ok, "parse should succeed")
	testing.expectf(t, ts.hour == 18, "hour got %d want 18", ts.hour)
	testing.expectf(t, ts.dow == 2, "dow got %d want 2 (Wed)", ts.dow)

	sat, ok2 := parse_iso8601("2026-03-14T05:15:12Z")
	testing.expect(t, ok2, "parse should succeed")
	testing.expectf(t, sat.hour == 5, "hour got %d want 5", sat.hour)
	testing.expectf(t, sat.dow == 5, "dow got %d want 5 (Sat)", sat.dow)
}

@(test)
test_timeparse_malformed :: proc(t: ^testing.T) {
	_, ok := parse_iso8601("nope")
	testing.expect(t, !ok, "short string should fail")
	_, ok2 := parse_iso8601("2026-03-11T18:4X:53Z")
	testing.expect(t, !ok2, "non-digit should fail")
}

@(test)
test_vectorize_legit_example :: proc(t: ^testing.T) {
	ts, _ := parse_iso8601("2026-03-11T18:45:53Z")
	txn := Txn {
		amount        = 41.12,
		installments  = 2,
		requested_at  = ts,
		cust_avg      = 82.24,
		tx_count_24h  = 3,
		mcc           = "5411",
		merch_avg     = 60.25,
		is_online     = false,
		card_present  = true,
		unknown_merch = false, // MERC-016 is a known merchant
		km_from_home  = 29.23,
		has_last      = false,
	}
	q := quantize(vectorize(&txn))
	want := [N_DIMS]i16{41, 1667, 500, 7826, 3333, -10000, -10000, 292, 1500, 0, 10000, 0, 1500, 60}
	for i in 0 ..< N_DIMS {
		testing.expectf(t, q[i] == want[i], "dim %d got %d want %d", i, q[i], want[i])
	}
	// is_online=0, card_present=1, unknown=0, has_history=0 -> 0b0010
	testing.expectf(t, bucket_key(q) == 0b0010, "bucket got %d", bucket_key(q))
}

@(test)
test_vectorize_fraud_example :: proc(t: ^testing.T) {
	ts, _ := parse_iso8601("2026-03-14T05:15:12Z")
	txn := Txn {
		amount        = 9505.97,
		installments  = 10,
		requested_at  = ts,
		cust_avg      = 81.28,
		tx_count_24h  = 20,
		mcc           = "7802",
		merch_avg     = 54.86,
		is_online     = false,
		card_present  = true,
		unknown_merch = true, // MERC-068 not in known list
		km_from_home  = 952.27,
		has_last      = false,
	}
	q := quantize(vectorize(&txn))
	want := [N_DIMS]i16{9506, 8333, 10000, 2174, 8333, -10000, -10000, 9523, 10000, 0, 10000, 10000, 7500, 55}
	for i in 0 ..< N_DIMS {
		testing.expectf(t, q[i] == want[i], "dim %d got %d want %d", i, q[i], want[i])
	}
	// is_online=0, card_present=1, unknown=1, has_history=0 -> 0b0110
	testing.expectf(t, bucket_key(q) == 0b0110, "bucket got %d", bucket_key(q))
}

@(test)
test_mcc_risk :: proc(t: ^testing.T) {
	testing.expect(t, mcc_risk("5411") == 0.15, "5411")
	testing.expect(t, mcc_risk("7995") == 0.85, "7995")
	testing.expect(t, mcc_risk("0000") == 0.5, "unknown -> 0.5")
}
