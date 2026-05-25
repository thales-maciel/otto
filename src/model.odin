package otto

// The search index: 3M quantized reference vectors organized as a single
// balanced KD-tree with per-node 16-dim bounding boxes for pruning. Splits are
// taken on the widest dimension at the median, so the large-range binary dims
// (is_online / card_present / unknown_merchant / history sentinels) are split
// first, which naturally separates the data the way an explicit bucket
// partition would, without a special case.
//
// On-disk / in-memory layout (one contiguous, mmap-friendly buffer):
//   [0   .. 64)            header (magic, version, n_total, n_nodes)
//   [64  .. 64 + n*32)     vectors: n * (16 x i16), in KD-leaf order
//   [.. .. .. + n)         labels:  n * u8 (1=fraud, 0=legit)
//   [align4 .. + n*4)      index:   n * u32, original dataset index (tie-break)
//   [align64 .. + nn*80)   nodes:   nn * KDNode
//
// model_build produces this exact buffer plus a Model view; the preprocess tool
// writes the buffer to a file and the server reads it back with model_open.

import "core:os"
import "core:strconv"

HEADER_SIZE :: 64
MAGIC :: u32(0x4F54544F) // "OTTO"
VERSION :: u32(2)
LEAF_SIZE :: #config(OTTO_LEAF_SIZE, 32) // max vectors per KD-tree leaf (build-time tunable)

// KDNode is a fixed 80-byte POD stored directly in the buffer.
// count != 0  => leaf: vectors are slots [lo, lo+count).
// count == 0  => internal: children are node indices `lo` (near) and `hi`.
KDNode :: struct {
	box_lo: [N_LANES]i16,
	box_hi: [N_LANES]i16,
	lo:     u32,
	count:  u32,
	hi:     u32,
	_pad:   u32,
}
#assert(size_of(KDNode) == 80)

Model :: struct {
	n_total: int,
	n_nodes: int,
	root:    u32,
	vectors: [^]i16, // n_total * N_LANES
	labels:  [^]u8, // n_total
	index:   [^]u32, // n_total, original dataset index
	nodes:   [^]KDNode, // n_nodes
	backing: []u8, // owns the buffer
}

@(private = "file")
align_up :: proc(x, a: int) -> int {
	return ((x + a - 1) / a) * a
}

@(private = "file")
section_offsets :: proc(n, n_nodes: int) -> (vec, lab, idx, nod, total: int) {
	vec = HEADER_SIZE
	lab = vec + n * N_LANES * 2
	idx = align_up(lab + n, 4)
	nod = align_up(idx + n * 4, 64)
	total = nod + n_nodes * size_of(KDNode)
	return
}

// ---- build --------------------------------------------------------------

@(private = "file")
Build :: struct {
	bvecs: [][N_LANES]i16,
	fraud: []u8,
	order: []u32, // permutation, reordered in place into KD-leaf order
	nodes: [dynamic]KDNode,
}

// model_build builds the KD-tree and serializes it into a fresh buffer,
// returning a Model view. The buffer is owned by m.backing (free w/ model_free).
model_build :: proc(
	qvecs: [][N_LANES]i16,
	fraud: []u8,
	allocator := context.allocator,
) -> (
	m: Model,
	ok: bool,
) {
	if len(qvecs) != len(fraud) {
		return {}, false
	}
	n := len(qvecs)

	b := Build {
		bvecs = qvecs,
		fraud = fraud,
		order = make([]u32, n, allocator),
		nodes = make([dynamic]KDNode, 0, n / 8 + 1, allocator),
	}
	defer delete(b.order, allocator)
	defer delete(b.nodes)
	for i in 0 ..< n {
		b.order[i] = u32(i)
	}
	if n > 0 {
		build_subtree(&b, 0, n)
	}
	n_nodes := len(b.nodes)

	vec_off, lab_off, idx_off, nod_off, total := section_offsets(n, n_nodes)
	buf := make([]u8, total, allocator)

	put_u32(buf, 0, MAGIC)
	put_u32(buf, 4, VERSION)
	put_u32(buf, 8, u32(n))
	put_u32(buf, 12, u32(n_nodes))

	// Materialize vectors/labels/index in KD-leaf order.
	vecs := transmute([^][N_LANES]i16)(&buf[vec_off])
	labs := transmute([^]u8)(&buf[lab_off])
	idxs := transmute([^]u32)(&buf[idx_off])
	for p in 0 ..< n {
		orig := b.order[p]
		vecs[p] = qvecs[orig]
		labs[p] = fraud[orig]
		idxs[p] = orig
	}
	if n_nodes > 0 {
		nods := transmute([^]KDNode)(&buf[nod_off])
		for i in 0 ..< n_nodes {
			nods[i] = b.nodes[i]
		}
	}

	m = model_view(buf)
	return m, true
}

@(private = "file")
build_subtree :: proc(b: ^Build, l, r: int) -> u32 {
	ni := u32(len(b.nodes))
	append(&b.nodes, KDNode{})
	node: KDNode
	compute_box(b, l, r, &node.box_lo, &node.box_hi)

	n := r - l
	// widest dimension
	dim := 0
	best := node.box_hi[0] - node.box_lo[0]
	for d in 1 ..< N_LANES {
		w := node.box_hi[d] - node.box_lo[d]
		if w > best {
			best = w
			dim = d
		}
	}

	if n <= LEAF_SIZE || best == 0 {
		node.lo = u32(l)
		node.count = u32(n)
		b.nodes[ni] = node
		return ni
	}

	mid := l + n / 2
	nth_element(b, l, r, mid, dim)
	left := build_subtree(b, l, mid)
	right := build_subtree(b, mid, r)
	node.lo = left
	node.count = 0
	node.hi = right
	b.nodes[ni] = node
	return ni
}

@(private = "file")
compute_box :: proc(b: ^Build, l, r: int, lo, hi: ^[N_LANES]i16) {
	for d in 0 ..< N_LANES {
		lo[d] = max(i16)
		hi[d] = min(i16)
	}
	for k in l ..< r {
		v := &b.bvecs[b.order[k]]
		for d in 0 ..< N_LANES {
			if v[d] < lo[d] do lo[d] = v[d]
			if v[d] > hi[d] do hi[d] = v[d]
		}
	}
}

// nth_element partitions b.order[l:r] around the k-th element by dimension dim
// (Hoare quickselect; tolerant of many equal keys).
@(private = "file")
nth_element :: proc(b: ^Build, l, r, k, dim: int) {
	lo := l
	hi := r - 1
	for lo < hi {
		pivot := b.bvecs[b.order[(lo + hi) / 2]][dim]
		i := lo - 1
		j := hi + 1
		for {
			i += 1
			for b.bvecs[b.order[i]][dim] < pivot {
				i += 1
			}
			j -= 1
			for b.bvecs[b.order[j]][dim] > pivot {
				j -= 1
			}
			if i >= j {
				break
			}
			b.order[i], b.order[j] = b.order[j], b.order[i]
		}
		if k <= j {
			hi = j
		} else {
			lo = j + 1
		}
	}
}

// ---- view / load --------------------------------------------------------

model_view :: proc(buf: []u8) -> (m: Model) {
	n := int(get_u32(buf, 8))
	nn := int(get_u32(buf, 12))
	vec_off, lab_off, idx_off, nod_off, _ := section_offsets(n, nn)
	m.n_total = n
	m.n_nodes = nn
	m.root = 0
	m.backing = buf
	m.vectors = transmute([^]i16)(&buf[vec_off])
	m.labels = transmute([^]u8)(&buf[lab_off])
	m.index = transmute([^]u32)(&buf[idx_off])
	if nn > 0 {
		m.nodes = transmute([^]KDNode)(&buf[nod_off])
	}
	return
}

model_valid :: proc(buf: []u8) -> bool {
	if len(buf) < HEADER_SIZE {
		return false
	}
	if get_u32(buf, 0) != MAGIC || get_u32(buf, 4) != VERSION {
		return false
	}
	n := int(get_u32(buf, 8))
	nn := int(get_u32(buf, 12))
	_, _, _, _, total := section_offsets(n, nn)
	return len(buf) >= total
}

model_open :: proc(path: string, allocator := context.allocator) -> (m: Model, ok: bool) {
	buf, err := os.read_entire_file_from_path(path, allocator)
	if err != nil {
		return {}, false
	}
	if !model_valid(buf) {
		delete(buf, allocator)
		return {}, false
	}
	return model_view(buf), true
}

model_free :: proc(m: ^Model, allocator := context.allocator) {
	delete(m.backing, allocator)
	m^ = {}
}

// ---- reference dataset parsing (build time) -----------------------------

// parse_references decodes the references.json array of {"vector":[..14..],
// "label":"fraud"|"legit"} into quantized vectors + label bytes. Reference
// vectors are already normalized (including -1 sentinels), so they are
// quantized without clamping.
parse_references :: proc(
	data: string,
	allocator := context.allocator,
) -> (
	vecs: [][N_LANES]i16,
	fraud: []u8,
	ok: bool,
) {
	context.allocator = allocator
	qv := make([dynamic][N_LANES]i16, 0, 1 << 16)
	fr := make([dynamic]u8, 0, 1 << 16)
	defer if !ok {
		delete(qv)
		delete(fr)
	}

	pos := skip_ws_s(data, 0)
	if pos >= len(data) || data[pos] != '[' {
		return nil, nil, false
	}
	pos += 1
	pos = skip_ws_s(data, pos)
	if pos < len(data) && data[pos] == ']' {
		return qv[:], fr[:], true
	}
	for {
		v, f, np, rok := parse_ref_object(data, pos)
		if !rok {
			return nil, nil, false
		}
		append(&qv, v)
		append(&fr, f)
		pos = skip_ws_s(data, np)
		if pos >= len(data) {
			return nil, nil, false
		}
		if data[pos] == ',' {
			pos += 1
			continue
		}
		if data[pos] == ']' {
			break
		}
		return nil, nil, false
	}
	ok = true
	return qv[:], fr[:], true
}

@(private = "file")
parse_ref_object :: proc(
	data: string,
	start: int,
) -> (
	vec: [N_LANES]i16,
	fraud: u8,
	newpos: int,
	ok: bool,
) {
	pos := skip_ws_s(data, start)
	if pos >= len(data) || data[pos] != '{' {
		return {}, 0, pos, false
	}
	pos += 1
	for {
		pos = skip_ws_s(data, pos)
		if pos < len(data) && data[pos] == '}' {
			return vec, fraud, pos + 1, true
		}
		key, kp, kok := scan_string(data, pos)
		if !kok {
			return {}, 0, pos, false
		}
		pos = skip_ws_s(data, kp)
		if pos >= len(data) || data[pos] != ':' {
			return {}, 0, pos, false
		}
		pos += 1
		switch key {
		case "vector":
			np, vok := scan_vector(data, pos, &vec)
			if !vok {
				return {}, 0, pos, false
			}
			pos = np
		case "label":
			s, sp, sok := scan_string(data, pos)
			if !sok {
				return {}, 0, pos, false
			}
			fraud = s == "fraud" ? 1 : 0
			pos = sp
		case:
			np, vok := skip_scalar_or_string(data, pos)
			if !vok {
				return {}, 0, pos, false
			}
			pos = np
		}
		pos = skip_ws_s(data, pos)
		if pos < len(data) && data[pos] == ',' {
			pos += 1
			continue
		}
	}
}

@(private = "file")
scan_vector :: proc(data: string, start: int, vec: ^[N_LANES]i16) -> (newpos: int, ok: bool) {
	pos := skip_ws_s(data, start)
	if pos >= len(data) || data[pos] != '[' {
		return pos, false
	}
	pos += 1
	i := 0
	for {
		pos = skip_ws_s(data, pos)
		if pos >= len(data) {
			return pos, false
		}
		if data[pos] == ']' {
			pos += 1
			break
		}
		num, np, nok := scan_number(data, pos)
		if !nok {
			return pos, false
		}
		if i < N_DIMS {
			vec[i] = quant_scalar(num)
		}
		i += 1
		pos = skip_ws_s(data, np)
		if pos < len(data) && data[pos] == ',' {
			pos += 1
			continue
		}
	}
	return pos, i == N_DIMS
}

// ---- string-based scanning primitives (build time) ----------------------

@(private = "file")
skip_ws_s :: proc(s: string, pos: int) -> int {
	p := pos
	for p < len(s) {
		c := s[p]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			p += 1
		} else {
			break
		}
	}
	return p
}

@(private = "file")
scan_string :: proc(s: string, start: int) -> (val: string, newpos: int, ok: bool) {
	pos := skip_ws_s(s, start)
	if pos >= len(s) || s[pos] != '"' {
		return "", pos, false
	}
	pos += 1
	b := pos
	for pos < len(s) {
		c := s[pos]
		if c == '\\' {
			pos += 2
			continue
		}
		if c == '"' {
			return s[b:pos], pos + 1, true
		}
		pos += 1
	}
	return "", pos, false
}

@(private = "file")
scan_number :: proc(s: string, start: int) -> (val: f64, newpos: int, ok: bool) {
	pos := skip_ws_s(s, start)
	b := pos
	for pos < len(s) {
		c := s[pos]
		if (c >= '0' && c <= '9') || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' {
			pos += 1
		} else {
			break
		}
	}
	if pos == b {
		return 0, pos, false
	}
	v, vok := strconv.parse_f64(s[b:pos])
	return v, pos, vok
}

@(private = "file")
skip_scalar_or_string :: proc(s: string, start: int) -> (newpos: int, ok: bool) {
	pos := skip_ws_s(s, start)
	if pos >= len(s) {
		return pos, false
	}
	if s[pos] == '"' {
		_, np, sok := scan_string(s, pos)
		return np, sok
	}
	b := pos
	for pos < len(s) {
		c := s[pos]
		if c == ',' || c == '}' || c == ']' {
			break
		}
		pos += 1
	}
	return pos, pos > b
}

// ---- little raw read/write helpers --------------------------------------

@(private = "file")
put_u32 :: proc(buf: []u8, off: int, v: u32) {
	(transmute(^u32)(&buf[off]))^ = v
}

@(private = "file")
get_u32 :: proc(buf: []u8, off: int) -> u32 {
	return (transmute(^u32)(&buf[off]))^
}
