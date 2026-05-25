package otto

// Parsing of the contest's ISO-8601 UTC timestamps, e.g. "2026-03-11T18:45:53Z".
// We only ever need: epoch seconds (for minute diffs), the UTC hour, and the
// day-of-week with Monday=0 .. Sunday=6 (per DETECTION_RULES.md).

Timestamp :: struct {
	epoch: i64, // seconds since 1970-01-01T00:00:00Z
	hour:  int, // 0..23
	dow:   int, // 0=Mon .. 6=Sun
}

// parse_iso8601 reads the fixed layout "YYYY-MM-DDTHH:MM:SS" (a trailing 'Z' or
// fractional seconds are ignored). Returns ok=false on a malformed prefix.
parse_iso8601 :: proc(s: string) -> (ts: Timestamp, ok: bool) {
	if len(s) < 19 {
		return {}, false
	}
	y, o1 := parse_digits(s, 0, 4)
	mo, o2 := parse_digits(s, 5, 2)
	d, o3 := parse_digits(s, 8, 2)
	h, o4 := parse_digits(s, 11, 2)
	mi, o5 := parse_digits(s, 14, 2)
	se, o6 := parse_digits(s, 17, 2)
	if !(o1 && o2 && o3 && o4 && o5 && o6) {
		return {}, false
	}
	days := days_from_civil(y, mo, d)
	ts = Timestamp {
		epoch = i64(days) * 86400 + i64(h) * 3600 + i64(mi) * 60 + i64(se),
		hour  = h,
		dow   = weekday_mon0(days),
	}
	return ts, true
}

@(private = "file")
parse_digits :: proc(s: string, off, n: int) -> (val: int, ok: bool) {
	if off + n > len(s) {
		return 0, false
	}
	v := 0
	for i in 0 ..< n {
		c := s[off + i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

// days_from_civil: days since 1970-01-01 for a proleptic-Gregorian (y, m, d).
// Howard Hinnant's algorithm (public domain). 1970-01-01 -> 0 (a Thursday).
@(private = "file")
days_from_civil :: proc(y, m, d: int) -> int {
	yy := y - (m <= 2 ? 1 : 0)
	era := (yy >= 0 ? yy : yy - 399) / 400
	yoe := yy - era * 400 // [0, 399]
	mp := m + (m > 2 ? -3 : 9) // [0, 11]
	doy := (153 * mp + 2) / 5 + d - 1 // [0, 365]
	doe := yoe * 365 + yoe / 4 - yoe / 100 + doy // [0, 146096]
	return era * 146097 + doe - 719468
}

// weekday_mon0: day-of-week with Monday=0 .. Sunday=6 from a day count where
// day 0 (1970-01-01) is a Thursday.
@(private = "file")
weekday_mon0 :: proc(days: int) -> int {
	sun0 := ((days % 7) + 7 + 4) % 7 // 0=Sunday
	return (sun0 + 6) % 7 // shift so Monday=0
}
