package otto

// Vectorization: turn a parsed transaction into the 14-dimensional feature
// vector defined in DETECTION_RULES.md, then quantize it for the search index.
//
// Quantization: every dimension is multiplied by 10000 and rounded to the
// nearest integer (i16). The reference dataset is published with 4-decimal
// precision, so x10000 integer math is effectively lossless and reproduces the
// exact distance ordering used to generate the truth labels. We pad 14 -> 16
// lanes (zeros) so the distance kernel runs over a power-of-two width.

N_DIMS :: 14
N_LANES :: 16
QSCALE :: 10000.0

Vec14 :: [N_DIMS]f32
QVec :: [N_LANES]i16

// Txn holds the decoded fields needed for vectorization. `unknown_merch` is
// derived during parsing (merchant.id not in customer.known_merchants).
Txn :: struct {
	amount:        f64,
	installments:  f64,
	requested_at:  Timestamp,
	cust_avg:      f64,
	tx_count_24h:  f64,
	mcc:           string,
	merch_avg:     f64,
	is_online:     bool,
	card_present:  bool,
	unknown_merch: bool,
	km_from_home:  f64,
	has_last:      bool,
	last_ts:       Timestamp,
	last_km:       f64,
}

// mcc_risk maps the 10 known MCC codes to their risk weight (default 0.5).
mcc_risk :: proc(mcc: string) -> f64 {
	switch mcc {
	case "5411":
		return 0.15
	case "5812":
		return 0.30
	case "5912":
		return 0.20
	case "5944":
		return 0.45
	case "7801":
		return 0.80
	case "7802":
		return 0.75
	case "7995":
		return 0.85
	case "4511":
		return 0.35
	case "5311":
		return 0.25
	case "5999":
		return 0.50
	}
	return 0.5
}

@(private = "file")
clamp01 :: proc(x: f64) -> f64 {
	return clamp(x, 0.0, 1.0)
}

// vectorize produces the 14-dim f32 feature vector. Indices 5 and 6 carry the
// sentinel -1 when there is no previous transaction.
vectorize :: proc(t: ^Txn) -> Vec14 {
	v: Vec14
	v[0] = f32(clamp01(t.amount / 10000.0))
	v[1] = f32(clamp01(t.installments / 12.0))
	ratio := t.cust_avg > 0 ? (t.amount / t.cust_avg) / 10.0 : 1.0
	v[2] = f32(clamp01(ratio))
	v[3] = f32(f64(t.requested_at.hour) / 23.0)
	v[4] = f32(f64(t.requested_at.dow) / 6.0)
	if t.has_last {
		mins := f64(t.requested_at.epoch - t.last_ts.epoch) / 60.0
		v[5] = f32(clamp01(mins / 1440.0))
		v[6] = f32(clamp01(t.last_km / 1000.0))
	} else {
		v[5] = -1
		v[6] = -1
	}
	v[7] = f32(clamp01(t.km_from_home / 1000.0))
	v[8] = f32(clamp01(t.tx_count_24h / 20.0))
	v[9] = t.is_online ? 1.0 : 0.0
	v[10] = t.card_present ? 1.0 : 0.0
	v[11] = t.unknown_merch ? 1.0 : 0.0
	v[12] = f32(mcc_risk(t.mcc))
	v[13] = f32(clamp01(t.merch_avg / 10000.0))
	return v
}

// quant_scalar rounds a single normalized value x10000 to i16 (half away from
// zero). The -1 sentinel becomes -10000. Used for both query and reference
// vectors so their quantization is bit-identical.
quant_scalar :: proc(x: f64) -> i16 {
	y := x * QSCALE
	return i16(y + (y >= 0 ? 0.5 : -0.5))
}

// quantize rounds each dim of a query vector. Lanes 14,15 remain zero.
quantize :: proc(v: Vec14) -> QVec {
	q: QVec
	for i in 0 ..< N_DIMS {
		q[i] = quant_scalar(f64(v[i]))
	}
	return q
}

// bucket_key derives the 4-bit partition key from the quantized binary dims:
// is_online, card_present, unknown_merchant, and has_history (dim 5 sentinel).
bucket_key :: proc(q: QVec) -> int {
	b0 := q[9] != 0 ? 1 : 0
	b1 := q[10] != 0 ? 1 : 0
	b2 := q[11] != 0 ? 1 : 0
	b3 := q[5] >= 0 ? 1 : 0
	return (b3 << 3) | (b2 << 2) | (b1 << 1) | b0
}
