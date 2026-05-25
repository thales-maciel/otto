package main

// Accuracy gate: run every entry of the contest's test-data.json through the
// classifier and compare against the published truth, reporting FP / FN / Err
// and the resulting detection score. This is NOT used for tuning — it only
// validates that our exact 5-NN reproduces the reference labels.
//
//   verify <model.bin> <test-data.json>

import otto "../../src"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

main :: proc() {
	if len(os.args) < 3 {
		fmt.eprintln("usage: verify <model.bin> <test-data.json>")
		os.exit(1)
	}
	m, ok := otto.model_open(os.args[1])
	if !ok {
		fmt.eprintfln("error: cannot open model %s", os.args[1])
		os.exit(1)
	}
	defer otto.model_free(&m)

	data, derr := os.read_entire_file_from_path(os.args[2], context.allocator)
	if derr != nil {
		fmt.eprintfln("error: cannot read %s: %v", os.args[2], derr)
		os.exit(1)
	}
	defer delete(data)
	s := string(data)

	estart := strings.index(s, "\"entries\"")
	if estart < 0 {
		fmt.eprintln("error: no entries array")
		os.exit(1)
	}
	pos := strings.index_byte(s[estart:], '[')
	if pos < 0 {
		fmt.eprintln("error: no entries [")
		os.exit(1)
	}
	pos += estart + 1

	n, fp, fn, err, score_mismatch := 0, 0, 0, 0, 0
	for {
		pos = skip_ws(s, pos)
		if pos >= len(s) || s[pos] == ']' {
			break
		}
		if s[pos] != '{' {
			break
		}
		entry, epos := extract_object(s, pos)
		pos = epos

		exp_approved := find_bool(entry, "expected_approved")
		req, rok := find_object(entry, "request")

		our_approved: bool
		if !rok {
			err += 1
		} else {
			txn, pok := otto.parse_payload(req)
			if !pok {
				err += 1
			} else {
				q := otto.quantize(otto.vectorize(&txn))
				count := otto.search_count(&m, &q)
				our_approved = count < 3 // score < 0.6
				exp_score := find_number(entry, "expected_fraud_score")
				if abs_f64(f64(count) / 5.0 - exp_score) > 1e-6 {
					score_mismatch += 1
				}
				if our_approved && !exp_approved {
					fn += 1 // fraud let through
				} else if !our_approved && exp_approved {
					fp += 1 // legit blocked
				}
			}
		}
		n += 1

		pos = skip_ws(s, pos)
		if pos < len(s) && s[pos] == ',' {
			pos += 1
		}
	}

	// detection score (EVALUATION.md)
	E := f64(1 * fp + 3 * fn + 5 * err)
	failure_rate := f64(fp + fn + err) / f64(n)
	eps := E / f64(n)
	score_det: f64
	if failure_rate > 0.15 {
		score_det = -3000
	} else {
		score_det = 1000 * math.log10(1.0 / max(eps, 0.001)) - 300 * math.log10(1.0 + E)
	}

	fmt.printfln("entries        : %d", n)
	fmt.printfln("FP (legit→deny): %d", fp)
	fmt.printfln("FN (fraud→appr): %d", fn)
	fmt.printfln("Err (non-200)  : %d", err)
	fmt.printfln("score mismatch : %d", score_mismatch)
	fmt.printfln("failure_rate   : %.4f%%", failure_rate * 100)
	fmt.printfln("score_det      : %.2f", score_det)
}

abs_f64 :: proc(x: f64) -> f64 {return x < 0 ? -x : x}

skip_ws :: proc(s: string, pos: int) -> int {
	p := pos
	for p < len(s) && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r') {
		p += 1
	}
	return p
}

// extract_object returns the balanced {...} starting at s[start] and the index
// just past it, respecting strings.
extract_object :: proc(s: string, start: int) -> (string, int) {
	depth := 0
	in_str := false
	i := start
	for i < len(s) {
		c := s[i]
		if in_str {
			if c == '\\' {
				i += 2
				continue
			}
			if c == '"' {
				in_str = false
			}
		} else {
			switch c {
			case '"':
				in_str = true
			case '{':
				depth += 1
			case '}':
				depth -= 1
				if depth == 0 {
					return s[start:i + 1], i + 1
				}
			}
		}
		i += 1
	}
	return "", len(s)
}

find_object :: proc(entry, key: string) -> (string, bool) {
	k := strings.concatenate({"\"", key, "\""})
	defer delete(k)
	ki := strings.index(entry, k)
	if ki < 0 {
		return "", false
	}
	ci := strings.index_byte(entry[ki:], '{')
	if ci < 0 {
		return "", false
	}
	obj, _ := extract_object(entry, ki + ci)
	return obj, len(obj) > 0
}

find_bool :: proc(entry, key: string) -> bool {
	v := value_after(entry, key)
	return strings.has_prefix(v, "true")
}

find_number :: proc(entry, key: string) -> f64 {
	v := value_after(entry, key)
	end := 0
	for end < len(v) {
		c := v[end]
		if (c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' {
			end += 1
		} else {
			break
		}
	}
	n, _ := strconv.parse_f64(v[:end])
	return n
}

// value_after returns the slice just after `"key":` (whitespace skipped).
value_after :: proc(entry, key: string) -> string {
	k := strings.concatenate({"\"", key, "\""})
	defer delete(k)
	ki := strings.index(entry, k)
	if ki < 0 {
		return ""
	}
	j := ki + len(k)
	for j < len(entry) && entry[j] != ':' {
		j += 1
	}
	j += 1
	for j < len(entry) && (entry[j] == ' ' || entry[j] == '\t') {
		j += 1
	}
	return entry[j:]
}
