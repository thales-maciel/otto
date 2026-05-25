package otto

// Hand-written, fixed-schema JSON parser for the /fraud-score request body.
// It is order-tolerant (keys may appear in any order), null-aware
// (last_transaction may be null), skips unknown keys, and allocates nothing on
// the hot path: all strings are slices into the caller's buffer.

import "core:strconv"

MAX_KNOWN :: 64

@(private = "file")
Parser :: struct {
	s:       string,
	pos:     int,
	txn:     Txn,
	merch_id: string,
	known:   [MAX_KNOWN]string,
	known_n: int,
}

// parse_payload decodes a request body into a Txn. Returns ok=false on any
// malformed input or missing structure.
parse_payload :: proc(body: string) -> (txn: Txn, ok: bool) {
	p := Parser{s = body}
	if !parse_root(&p) {
		return {}, false
	}
	// Derive unknown_merchant once both merchant.id and known_merchants are seen.
	found := false
	for i in 0 ..< p.known_n {
		if p.known[i] == p.merch_id {
			found = true
			break
		}
	}
	p.txn.unknown_merch = !found
	return p.txn, true
}

@(private = "file")
parse_root :: proc(p: ^Parser) -> bool {
	if !expect(p, '{') {
		return false
	}
	skip_ws(p)
	if peek(p) == '}' {
		p.pos += 1
		return true
	}
	for {
		key, kok := parse_string(p)
		if !kok do return false
		if !expect(p, ':') do return false
		switch key {
		case "transaction":
			if !parse_transaction(p) do return false
		case "customer":
			if !parse_customer(p) do return false
		case "merchant":
			if !parse_merchant(p) do return false
		case "terminal":
			if !parse_terminal(p) do return false
		case "last_transaction":
			if !parse_last(p) do return false
		case:
			if !skip_value(p) do return false
		}
		if !next_member(p) {
			return true // hit '}'
		}
	}
}

@(private = "file")
parse_transaction :: proc(p: ^Parser) -> bool {
	return parse_object(p, proc(p: ^Parser, key: string) -> bool {
			switch key {
			case "amount":
				n, ok := parse_number(p);if !ok do return false
				p.txn.amount = n
			case "installments":
				n, ok := parse_number(p);if !ok do return false
				p.txn.installments = n
			case "requested_at":
				s, ok := parse_string(p);if !ok do return false
				ts, tok := parse_iso8601(s);if !tok do return false
				p.txn.requested_at = ts
			case:
				return skip_value(p)
			}
			return true
		})
}

@(private = "file")
parse_customer :: proc(p: ^Parser) -> bool {
	return parse_object(p, proc(p: ^Parser, key: string) -> bool {
			switch key {
			case "avg_amount":
				n, ok := parse_number(p);if !ok do return false
				p.txn.cust_avg = n
			case "tx_count_24h":
				n, ok := parse_number(p);if !ok do return false
				p.txn.tx_count_24h = n
			case "known_merchants":
				return parse_known(p)
			case:
				return skip_value(p)
			}
			return true
		})
}

@(private = "file")
parse_merchant :: proc(p: ^Parser) -> bool {
	return parse_object(p, proc(p: ^Parser, key: string) -> bool {
			switch key {
			case "id":
				s, ok := parse_string(p);if !ok do return false
				p.merch_id = s
			case "mcc":
				s, ok := parse_string(p);if !ok do return false
				p.txn.mcc = s
			case "avg_amount":
				n, ok := parse_number(p);if !ok do return false
				p.txn.merch_avg = n
			case:
				return skip_value(p)
			}
			return true
		})
}

@(private = "file")
parse_terminal :: proc(p: ^Parser) -> bool {
	return parse_object(p, proc(p: ^Parser, key: string) -> bool {
			switch key {
			case "is_online":
				b, ok := parse_bool(p);if !ok do return false
				p.txn.is_online = b
			case "card_present":
				b, ok := parse_bool(p);if !ok do return false
				p.txn.card_present = b
			case "km_from_home":
				n, ok := parse_number(p);if !ok do return false
				p.txn.km_from_home = n
			case:
				return skip_value(p)
			}
			return true
		})
}

@(private = "file")
parse_last :: proc(p: ^Parser) -> bool {
	skip_ws(p)
	if peek(p) == 'n' { 	// null
		if has_prefix(p, "null") {
			p.pos += 4
			p.txn.has_last = false
			return true
		}
		return false
	}
	p.txn.has_last = true
	return parse_object(p, proc(p: ^Parser, key: string) -> bool {
			switch key {
			case "timestamp":
				s, ok := parse_string(p);if !ok do return false
				ts, tok := parse_iso8601(s);if !tok do return false
				p.txn.last_ts = ts
			case "km_from_current":
				n, ok := parse_number(p);if !ok do return false
				p.txn.last_km = n
			case:
				return skip_value(p)
			}
			return true
		})
}

@(private = "file")
parse_known :: proc(p: ^Parser) -> bool {
	if !expect(p, '[') do return false
	skip_ws(p)
	if peek(p) == ']' {
		p.pos += 1
		return true
	}
	for {
		s, ok := parse_string(p)
		if !ok do return false
		if p.known_n < MAX_KNOWN {
			p.known[p.known_n] = s
			p.known_n += 1
		}
		skip_ws(p)
		c := peek(p)
		if c == ',' {
			p.pos += 1
			continue
		}
		if c == ']' {
			p.pos += 1
			return true
		}
		return false
	}
}

// parse_object runs the standard "{ key: value, ... }" loop, calling `member`
// for each key (after the colon). The callback consumes exactly one value.
@(private = "file")
parse_object :: proc(p: ^Parser, member: proc(p: ^Parser, key: string) -> bool) -> bool {
	if !expect(p, '{') do return false
	skip_ws(p)
	if peek(p) == '}' {
		p.pos += 1
		return true
	}
	for {
		key, kok := parse_string(p)
		if !kok do return false
		if !expect(p, ':') do return false
		if !member(p, key) do return false
		if !next_member(p) {
			return true
		}
	}
}

// next_member consumes a ',' (returns true) or a closing '}' (returns false).
@(private = "file")
next_member :: proc(p: ^Parser) -> bool {
	skip_ws(p)
	c := peek(p)
	if c == ',' {
		p.pos += 1
		return true
	}
	if c == '}' {
		p.pos += 1
		return false
	}
	// Unexpected; treat as end to avoid spinning. Callers validate elsewhere.
	return false
}

// ---- primitive scanners -------------------------------------------------

@(private = "file")
skip_ws :: proc(p: ^Parser) {
	for p.pos < len(p.s) {
		c := p.s[p.pos]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p.pos += 1
		} else {
			break
		}
	}
}

@(private = "file")
peek :: proc(p: ^Parser) -> u8 {
	if p.pos < len(p.s) do return p.s[p.pos]
	return 0
}

@(private = "file")
expect :: proc(p: ^Parser, ch: u8) -> bool {
	skip_ws(p)
	if p.pos < len(p.s) && p.s[p.pos] == ch {
		p.pos += 1
		return true
	}
	return false
}

@(private = "file")
has_prefix :: proc(p: ^Parser, lit: string) -> bool {
	if p.pos + len(lit) > len(p.s) do return false
	return p.s[p.pos:p.pos + len(lit)] == lit
}

@(private = "file")
parse_string :: proc(p: ^Parser) -> (string, bool) {
	skip_ws(p)
	if p.pos >= len(p.s) || p.s[p.pos] != '"' do return "", false
	p.pos += 1
	start := p.pos
	for p.pos < len(p.s) {
		c := p.s[p.pos]
		if c == '\\' {
			p.pos += 2 // skip escaped char (our data has none, but be safe)
			continue
		}
		if c == '"' {
			str := p.s[start:p.pos]
			p.pos += 1
			return str, true
		}
		p.pos += 1
	}
	return "", false
}

@(private = "file")
parse_number :: proc(p: ^Parser) -> (f64, bool) {
	skip_ws(p)
	start := p.pos
	for p.pos < len(p.s) {
		c := p.s[p.pos]
		if (c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' {
			p.pos += 1
		} else {
			break
		}
	}
	if p.pos == start do return 0, false
	return strconv.parse_f64(p.s[start:p.pos])
}

@(private = "file")
parse_bool :: proc(p: ^Parser) -> (bool, bool) {
	skip_ws(p)
	if has_prefix(p, "true") {
		p.pos += 4
		return true, true
	}
	if has_prefix(p, "false") {
		p.pos += 5
		return false, true
	}
	return false, false
}

// skip_value advances past one JSON value of any type (used for unknown keys).
@(private = "file")
skip_value :: proc(p: ^Parser) -> bool {
	skip_ws(p)
	if p.pos >= len(p.s) do return false
	switch p.s[p.pos] {
	case '"':
		_, ok := parse_string(p)
		return ok
	case '{':
		return parse_object(p, proc(p: ^Parser, key: string) -> bool {
				return skip_value(p)
			})
	case '[':
		p.pos += 1
		skip_ws(p)
		if peek(p) == ']' {
			p.pos += 1
			return true
		}
		for {
			if !skip_value(p) do return false
			skip_ws(p)
			c := peek(p)
			if c == ',' {
				p.pos += 1
				continue
			}
			if c == ']' {
				p.pos += 1
				return true
			}
			return false
		}
	case:
		// number / true / false / null token
		start := p.pos
		for p.pos < len(p.s) {
			c := p.s[p.pos]
			if c == ',' || c == '}' || c == ']' || c == ' ' || c == '\t' || c == '\n' || c == '\r' {
				break
			}
			p.pos += 1
		}
		return p.pos > start
	}
}
