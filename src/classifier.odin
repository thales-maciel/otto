package otto

// Exact k=5 nearest-neighbour search over the KD-tree, with bounding-box
// pruning and nearer-child-first descent. Distances are squared Euclidean over
// i16 lanes accumulated in i64 (16 lanes x (2*10000)^2 overflows i32). The
// inner kernels are written to auto-vectorize under -microarch:haswell.

K :: 5

// sq_dist is the squared Euclidean distance between a query and a reference
// vector over all N_LANES lanes.
sq_dist :: #force_inline proc "contextless" (q: ^QVec, r: [^]i16) -> i64 {
	// Square in i32 (diff <= +/-20000, square <= 4e8, fits i32) and widen to
	// i64 only at the accumulate. AVX2 has no 64-bit integer multiply, so doing
	// the multiply in i64 forces scalar imul; in i32 it vectorizes
	// (vpmovsxwd + vpmulld + vpaddq) under -microarch:haswell.
	acc: i64 = 0
	#no_bounds_check for i in 0 ..< N_LANES {
		d := i32(q[i]) - i32(r[i])
		acc += i64(d * d)
	}
	return acc
}

// box_lb is a lower bound on the squared distance from q to any point inside an
// axis-aligned box [lo, hi].
box_lb :: #force_inline proc "contextless" (q: ^QVec, lo, hi: ^[N_LANES]i16) -> i64 {
	acc: i64 = 0
	#no_bounds_check for i in 0 ..< N_LANES {
		qi := i32(q[i])
		// branchless gap-to-box: 0 inside [lo,hi], else distance to the side
		g := max(i32(lo[i]) - qi, qi - i32(hi[i]), 0)
		acc += i64(g * g)
	}
	return acc
}

// TopK keeps the K nearest seen so far, ordered conceptually by (dist, gidx) so
// ties break toward the smaller original index — deterministic and matching the
// brute-force oracle.
TopK :: struct {
	dist:  [K]i64,
	gidx:  [K]u32,
	fraud: [K]u8,
	n:     int,
}

@(private = "file")
topk_worst_slot :: proc "contextless" (t: ^TopK) -> int {
	mi := 0
	for i in 1 ..< K {
		if t.dist[i] > t.dist[mi] || (t.dist[i] == t.dist[mi] && t.gidx[i] > t.gidx[mi]) {
			mi = i
		}
	}
	return mi
}

topk_worst_dist :: proc "contextless" (t: ^TopK) -> i64 {
	if t.n < K {
		return max(i64)
	}
	w := t.dist[0]
	for i in 1 ..< K {
		if t.dist[i] > w {
			w = t.dist[i]
		}
	}
	return w
}

topk_consider :: proc "contextless" (t: ^TopK, d: i64, gi: u32, f: u8) {
	if t.n < K {
		t.dist[t.n] = d
		t.gidx[t.n] = gi
		t.fraud[t.n] = f
		t.n += 1
		return
	}
	mi := topk_worst_slot(t)
	// replace if (d, gi) < (worst.dist, worst.gidx) lexicographically
	if d < t.dist[mi] || (d == t.dist[mi] && gi < t.gidx[mi]) {
		t.dist[mi] = d
		t.gidx[mi] = gi
		t.fraud[mi] = f
	}
}

// kd_search descends the tree, nearer child first, pruning subtrees whose box
// lower bound cannot beat the current 5th-nearest.
@(private = "file")
kd_search :: proc(m: ^Model, q: ^QVec, top: ^TopK) {
	if m.n_nodes == 0 {
		return
	}
	stack: [96]u32
	sp := 0
	stack[sp] = m.root
	sp += 1
	nodes := m.nodes
	for sp > 0 {
		sp -= 1
		node := &nodes[stack[sp]]
		if top.n == K && box_lb(q, &node.box_lo, &node.box_hi) > topk_worst_dist(top) {
			continue
		}
		if node.count != 0 {
			#no_bounds_check for s in node.lo ..< node.lo + node.count {
				r := transmute([^]i16)(&m.vectors[int(s) * N_LANES])
				topk_consider(top, sq_dist(q, r), m.index[s], m.labels[s])
			}
		} else {
			l := node.lo
			rt := node.hi
			lbl := box_lb(q, &nodes[l].box_lo, &nodes[l].box_hi)
			lbr := box_lb(q, &nodes[rt].box_lo, &nodes[rt].box_hi)
			// push farther child first so the nearer one is popped first
			if lbl <= lbr {
				stack[sp] = rt
				stack[sp + 1] = l
			} else {
				stack[sp] = l
				stack[sp + 1] = rt
			}
			sp += 2
		}
	}
}

// search_count returns the number of frauds among the 5 nearest (0..5). This
// is the hot-path entry point; the HTTP layer maps it directly to one of 6
// precomputed responses.
search_count :: proc(m: ^Model, q: ^QVec) -> int {
	top: TopK
	kd_search(m, q, &top)
	frauds := 0
	for i in 0 ..< top.n {
		frauds += int(top.fraud[i])
	}
	return frauds
}

// search returns the fraud_score (fraction of frauds among the 5 nearest).
search :: proc(m: ^Model, q: ^QVec) -> f32 {
	return f32(search_count(m, q)) / f32(K)
}

// approved applies the fixed 0.6 threshold.
approved :: proc(fraud_score: f32) -> bool {
	return fraud_score < 0.6
}

// brute_fraud_score is the reference (oracle) implementation: scan every vector
// in original order, keep the 5 nearest by (dist, index), return frauds/5.
brute_fraud_score :: proc(qvecs: [][N_LANES]i16, fraud: []u8, q: ^QVec) -> f32 {
	top: TopK
	for i in 0 ..< len(qvecs) {
		r := transmute([^]i16)(&qvecs[i][0])
		topk_consider(&top, sq_dist(q, r), u32(i), fraud[i])
	}
	frauds := 0
	for i in 0 ..< top.n {
		frauds += int(top.fraud[i])
	}
	return f32(frauds) / f32(K)
}
