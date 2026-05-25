package otto

import "core:testing"

@(test)
test_parse_legit_payload :: proc(t: ^testing.T) {
	body := `{
		"id": "tx-1329056812",
		"transaction": { "amount": 41.12, "installments": 2, "requested_at": "2026-03-11T18:45:53Z" },
		"customer": { "avg_amount": 82.24, "tx_count_24h": 3, "known_merchants": ["MERC-003", "MERC-016"] },
		"merchant": { "id": "MERC-016", "mcc": "5411", "avg_amount": 60.25 },
		"terminal": { "is_online": false, "card_present": true, "km_from_home": 29.2331036248 },
		"last_transaction": null
	}`
	txn, ok := parse_payload(body)
	testing.expect(t, ok, "parse should succeed")
	testing.expect(t, !txn.has_last, "last_transaction null -> has_last=false")
	testing.expect(t, !txn.unknown_merch, "MERC-016 is known")
	testing.expect(t, txn.card_present && !txn.is_online, "terminal flags")

	q := quantize(vectorize(&txn))
	want := [N_DIMS]i16{41, 1667, 500, 7826, 3333, -10000, -10000, 292, 1500, 0, 10000, 0, 1500, 60}
	for i in 0 ..< N_DIMS {
		testing.expectf(t, q[i] == want[i], "dim %d got %d want %d", i, q[i], want[i])
	}
}

@(test)
test_parse_with_last_transaction :: proc(t: ^testing.T) {
	body := `{
		"id": "tx-3576980410",
		"transaction": { "amount": 384.88, "installments": 3, "requested_at": "2026-03-11T20:23:35Z" },
		"customer": { "avg_amount": 769.76, "tx_count_24h": 3, "known_merchants": ["MERC-009","MERC-001"] },
		"merchant": { "id": "MERC-001", "mcc": "5912", "avg_amount": 298.95 },
		"terminal": { "is_online": false, "card_present": true, "km_from_home": 13.7090520965 },
		"last_transaction": { "timestamp": "2026-03-11T14:58:35Z", "km_from_current": 18.8626479774 }
	}`
	txn, ok := parse_payload(body)
	testing.expect(t, ok, "parse should succeed")
	testing.expect(t, txn.has_last, "has_last=true")
	testing.expect(t, !txn.unknown_merch, "MERC-001 is known")

	q := quantize(vectorize(&txn))
	// 5h25m = 325 min -> 325/1440 -> 2257 ; 18.8626 km -> 189
	testing.expectf(t, q[5] == 2257, "minutes dim got %d want 2257", q[5])
	testing.expectf(t, q[6] == 189, "km_from_last dim got %d want 189", q[6])
	testing.expect(t, bucket_key(q) == 0b1010, "has_history + card_present")
}

@(test)
test_parse_key_reordering :: proc(t: ^testing.T) {
	// Same data as legit example, with top-level and nested keys shuffled and
	// extra unknown keys interleaved.
	body := `{
		"last_transaction": null,
		"terminal": { "km_from_home": 29.23, "card_present": true, "extra": [1,2,3], "is_online": false },
		"merchant": { "avg_amount": 60.25, "mcc": "5411", "id": "MERC-016" },
		"id": "tx-1329056812",
		"customer": { "known_merchants": ["MERC-003", "MERC-016"], "tx_count_24h": 3, "avg_amount": 82.24 },
		"transaction": { "requested_at": "2026-03-11T18:45:53Z", "installments": 2, "amount": 41.12 },
		"unused": {"a": {"b": [true, null, "x"]}}
	}`
	txn, ok := parse_payload(body)
	testing.expect(t, ok, "parse should succeed despite reordering + unknown keys")
	q := quantize(vectorize(&txn))
	want := [N_DIMS]i16{41, 1667, 500, 7826, 3333, -10000, -10000, 292, 1500, 0, 10000, 0, 1500, 60}
	for i in 0 ..< N_DIMS {
		testing.expectf(t, q[i] == want[i], "dim %d got %d want %d", i, q[i], want[i])
	}
}

@(test)
test_parse_unknown_merchant :: proc(t: ^testing.T) {
	body := `{
		"id": "x",
		"transaction": { "amount": 10, "installments": 1, "requested_at": "2026-03-11T18:45:53Z" },
		"customer": { "avg_amount": 100, "tx_count_24h": 1, "known_merchants": ["MERC-001"] },
		"merchant": { "id": "MERC-999", "mcc": "0000", "avg_amount": 10 },
		"terminal": { "is_online": true, "card_present": false, "km_from_home": 5 },
		"last_transaction": null
	}`
	txn, ok := parse_payload(body)
	testing.expect(t, ok, "parse should succeed")
	testing.expect(t, txn.unknown_merch, "MERC-999 not in known list -> unknown")
}

@(test)
test_parse_malformed :: proc(t: ^testing.T) {
	_, ok1 := parse_payload(`not json`)
	testing.expect(t, !ok1, "garbage rejected")
	_, ok2 := parse_payload(`{"transaction": {`)
	testing.expect(t, !ok2, "truncated rejected")
	_, ok3 := parse_payload(``)
	testing.expect(t, !ok3, "empty rejected")
}
