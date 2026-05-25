package otto

// An epoll HTTP/1.1 server (keepalive, pipelining-tolerant). To avoid
// head-of-line blocking — where one slow KD-tree query would stall every other
// ready request on a single event loop — the server runs N worker threads, each
// with its own SO_REUSEPORT listen socket and epoll instance. The kernel
// load-balances connections across them. The model and the precomputed
// responses are read-only, so workers share them without any locking.
//
// The hot path parses the request in place and writes one of 6 precomputed
// responses — no per-request allocation or float formatting.

import "core:fmt"
import linux "core:sys/linux"
import "core:thread"

BUF_SIZE :: 16384 // per-connection buffer; requests are < 1 KB
MAX_EVENTS :: 256
LISTEN_BACKLOG :: 1024

Conn :: struct {
	buf: [BUF_SIZE]u8,
	len: int,
}

// Server holds everything that is read-only after startup and shared by all
// worker threads.
Server :: struct {
	model:     ^Model,
	responses: [6][]u8, // fraud_count 0..5 -> full HTTP response
	ready:     []u8,
	bad:       []u8,
	notfound:  []u8,
}

// Worker holds the per-thread mutable state.
Worker :: struct {
	server: ^Server,
	port:   u16,
	epfd:   linux.Fd,
	conns:  [dynamic]^Conn, // indexed by fd
}

// server_make precomputes every response the server can ever emit.
server_make :: proc(model: ^Model) -> Server {
	s: Server
	s.model = model
	bodies := [6]string {
		`{"approved":true,"fraud_score":0.0}`,
		`{"approved":true,"fraud_score":0.2}`,
		`{"approved":true,"fraud_score":0.4}`,
		`{"approved":false,"fraud_score":0.6}`,
		`{"approved":false,"fraud_score":0.8}`,
		`{"approved":false,"fraud_score":1.0}`,
	}
	for i in 0 ..< 6 {
		s.responses[i] = build_response("200 OK", "application/json", bodies[i])
	}
	s.ready = build_response("200 OK", "text/plain", "ok")
	s.bad = build_response("400 Bad Request", "text/plain", "")
	s.notfound = build_response("404 Not Found", "text/plain", "")
	return s
}

@(private = "file")
build_response :: proc(status, ctype, body: string) -> []u8 {
	str := fmt.aprintf(
		"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: keep-alive\r\n\r\n%s",
		status,
		ctype,
		len(body),
		body,
	)
	return transmute([]u8)str
}

// server_run spawns `workers` event loops (>=1) and runs one on the calling
// thread. Never returns under normal operation.
server_run :: proc(s: ^Server, port: u16, workers: int) -> bool {
	n := max(workers, 1)
	for i in 1 ..< n {
		w := new(Worker)
		w.server = s
		w.port = port
		thread.create_and_start_with_poly_data(w, worker_run)
	}
	main_worker := new(Worker)
	main_worker.server = s
	main_worker.port = port
	worker_run(main_worker)
	return true
}

worker_run :: proc(w: ^Worker) {
	lfd, serr := linux.socket(.INET, .STREAM, {.NONBLOCK}, .TCP)
	if serr != .NONE {
		fmt.eprintfln("socket: %v", serr)
		return
	}
	one: i32 = 1
	_ = linux.setsockopt_sock(lfd, linux.SOL_SOCKET, .REUSEADDR, &one)
	_ = linux.setsockopt_sock(lfd, linux.SOL_SOCKET, .REUSEPORT, &one)

	addr := linux.Sock_Addr_In {
		sin_family = .INET,
		sin_port   = u16be(w.port),
		sin_addr   = {0, 0, 0, 0},
	}
	if berr := linux.bind(lfd, &addr); berr != .NONE {
		fmt.eprintfln("bind :%d: %v", w.port, berr)
		return
	}
	if lerr := linux.listen(lfd, LISTEN_BACKLOG); lerr != .NONE {
		fmt.eprintfln("listen: %v", lerr)
		return
	}

	epfd, eerr := linux.epoll_create1({})
	if eerr != .NONE {
		fmt.eprintfln("epoll_create1: %v", eerr)
		return
	}
	w.epfd = epfd
	lev := linux.EPoll_Event {
		events = {.IN},
		data = {fd = lfd},
	}
	_ = linux.epoll_ctl(epfd, .ADD, lfd, &lev)

	events: [MAX_EVENTS]linux.EPoll_Event
	for {
		nev, werr := linux.epoll_wait(epfd, raw_data(events[:]), MAX_EVENTS, -1)
		if werr != .NONE {
			if werr == .EINTR {
				continue
			}
			fmt.eprintfln("epoll_wait: %v", werr)
			return
		}
		for i in 0 ..< int(nev) {
			fd := events[i].data.fd
			if fd == lfd {
				accept_all(w, lfd)
			} else {
				on_readable(w, fd)
			}
		}
	}
}

@(private = "file")
accept_all :: proc(w: ^Worker, lfd: linux.Fd) {
	for {
		addr: linux.Sock_Addr_In
		cfd, err := linux.accept(lfd, &addr, {.NONBLOCK})
		if err == .EAGAIN || err == .EWOULDBLOCK {
			break
		}
		if err != .NONE {
			break
		}
		nodelay: i32 = 1
		_ = linux.setsockopt_tcp(cfd, linux.SOL_TCP, .NODELAY, &nodelay)
		ev := linux.EPoll_Event {
			events = {.IN},
			data = {fd = cfd},
		}
		if linux.epoll_ctl(w.epfd, .ADD, cfd, &ev) != .NONE {
			linux.close(cfd)
			continue
		}
		c := get_conn(w, cfd)
		c.len = 0
	}
}

@(private = "file")
on_readable :: proc(w: ^Worker, fd: linux.Fd) {
	c := get_conn(w, fd)
	for {
		if c.len >= BUF_SIZE {
			close_conn(w, fd) // request too large for our buffer
			return
		}
		n, err := linux.read(fd, c.buf[c.len:])
		if err == .EAGAIN || err == .EWOULDBLOCK {
			return
		}
		if err != .NONE || n == 0 {
			close_conn(w, fd)
			return
		}
		c.len += n
		if !process_buffer(w.server, fd, c) {
			close_conn(w, fd)
			return
		}
	}
}

// process_buffer consumes every complete request currently buffered. Returns
// false if the connection should be closed.
@(private = "file")
process_buffer :: proc(s: ^Server, fd: linux.Fd, c: ^Conn) -> bool {
	for {
		hdr_end := find_header_end(c.buf[:c.len])
		if hdr_end < 0 {
			return c.len < BUF_SIZE // wait for more, unless buffer is full
		}
		head := c.buf[:hdr_end]
		body_start := hdr_end + 4
		clen := parse_content_length(head)
		total := body_start + clen
		if total > BUF_SIZE {
			write_all(fd, s.bad)
			return false
		}
		if c.len < total {
			return true // body incomplete; wait for more
		}

		if !handle_request(s, fd, head, c.buf[body_start:total]) {
			return false
		}

		// shift any pipelined leftover to the front
		leftover := c.len - total
		if leftover > 0 {
			copy(c.buf[:leftover], c.buf[total:c.len])
		}
		c.len = leftover
		if c.len == 0 {
			return true
		}
	}
}

@(private = "file")
handle_request :: proc(s: ^Server, fd: linux.Fd, head: []u8, body: []u8) -> bool {
	method, path := parse_request_line(head)
	switch {
	case method == "GET" && path_match(path, "/ready"):
		return write_all(fd, s.ready)
	case method == "POST" && path_match(path, "/fraud-score"):
		txn, ok := parse_payload(string(body))
		if !ok {
			return write_all(fd, s.bad)
		}
		q := quantize(vectorize(&txn))
		count := search_count(s.model, &q)
		return write_all(fd, s.responses[count])
	case:
		return write_all(fd, s.notfound)
	}
}

// ---- HTTP parsing helpers -----------------------------------------------

@(private = "file")
find_header_end :: proc(b: []u8) -> int {
	if len(b) < 4 {
		return -1
	}
	for i in 0 ..= len(b) - 4 {
		if b[i] == '\r' && b[i + 1] == '\n' && b[i + 2] == '\r' && b[i + 3] == '\n' {
			return i
		}
	}
	return -1
}

@(private = "file")
parse_request_line :: proc(head: []u8) -> (method: string, path: string) {
	// "METHOD PATH HTTP/1.1"
	sp1 := -1
	for i in 0 ..< len(head) {
		if head[i] == ' ' {
			sp1 = i
			break
		}
	}
	if sp1 < 0 {
		return "", ""
	}
	method = string(head[:sp1])
	start := sp1 + 1
	sp2 := -1
	for i in start ..< len(head) {
		if head[i] == ' ' || head[i] == '\r' {
			sp2 = i
			break
		}
	}
	if sp2 < 0 {
		return method, ""
	}
	path = string(head[start:sp2])
	return method, path
}

// path_match compares the path ignoring any query string.
@(private = "file")
path_match :: proc(path, want: string) -> bool {
	if len(path) < len(want) {
		return false
	}
	if path[:len(want)] != want {
		return false
	}
	return len(path) == len(want) || path[len(want)] == '?'
}

@(private = "file")
parse_content_length :: proc(head: []u8) -> int {
	// case-insensitive scan for "content-length:"
	key := "content-length"
	i := 0
	for i + len(key) <= len(head) {
		if ieq(head[i:i + len(key)], key) && i + len(key) < len(head) && head[i + len(key)] == ':' {
			j := i + len(key) + 1
			for j < len(head) && (head[j] == ' ' || head[j] == '\t') {
				j += 1
			}
			v := 0
			for j < len(head) && head[j] >= '0' && head[j] <= '9' {
				v = v * 10 + int(head[j] - '0')
				j += 1
			}
			return v
		}
		i += 1
	}
	return 0
}

@(private = "file")
ieq :: proc(b: []u8, lower: string) -> bool {
	if len(b) != len(lower) {
		return false
	}
	for i in 0 ..< len(b) {
		c := b[i]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		if c != lower[i] {
			return false
		}
	}
	return true
}

// ---- io / connection pool -----------------------------------------------

@(private = "file")
write_all :: proc(fd: linux.Fd, data: []u8) -> bool {
	sent := 0
	for sent < len(data) {
		n, err := linux.write(fd, data[sent:])
		if err == .EAGAIN || err == .EWOULDBLOCK {
			continue
		}
		if err != .NONE || n <= 0 {
			return false
		}
		sent += n
	}
	return true
}

@(private = "file")
get_conn :: proc(w: ^Worker, fd: linux.Fd) -> ^Conn {
	idx := int(fd)
	for len(w.conns) <= idx {
		append(&w.conns, nil)
	}
	if w.conns[idx] == nil {
		w.conns[idx] = new(Conn)
	}
	return w.conns[idx]
}

@(private = "file")
close_conn :: proc(w: ^Worker, fd: linux.Fd) {
	_ = linux.epoll_ctl(w.epfd, .DEL, fd, nil)
	linux.close(fd)
	idx := int(fd)
	if idx < len(w.conns) && w.conns[idx] != nil {
		w.conns[idx].len = 0 // keep the buffer allocated for reuse
	}
}
