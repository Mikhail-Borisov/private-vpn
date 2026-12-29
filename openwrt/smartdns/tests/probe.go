// Build this file alone (go build -o probe probe.go). Run on Linux with
// ./probe ./smartdns ./probe.so in an isolated loopback-only namespace.
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	pass    = "127.0.0.1"
	veto    = "127.0.0.2"
	timeout = 3 * time.Second
)

var be = binary.BigEndian

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func check(ok bool, format string, args ...any) {
	if !ok {
		panic(fmt.Sprintf(format, args...))
	}
}

func read(path string) []byte {
	b, err := os.ReadFile(path)
	must(err)
	return b
}

func await(ready func() bool, what string) {
	deadline := time.Now().Add(timeout)
	for !ready() {
		check(time.Now().Before(deadline), "timeout waiting for %s", what)
		time.Sleep(10 * time.Millisecond)
	}
}

type query struct {
	id               uint16
	name             string
	rd, cd, edns, do bool
	wantTTL          uint32
}

func (q query) wire() []byte {
	b := make([]byte, 12)
	be.PutUint16(b, q.id)
	if q.rd {
		b[2] = 1
	}
	if q.cd {
		b[3] = 16
	}
	b[5] = 1
	for _, label := range strings.Split(q.name, ".") {
		b = append(b, byte(len(label)))
		b = append(b, label...)
	}
	b = append(b, 0, 0, 1, 0, 1) // A IN
	if q.edns {
		b[11] = 1
		b = append(b, 0, 0, 41, 4, 208, 0, 0, 0, 0, 0, 0)
		if q.do {
			b[len(b)-4] = 0x80
		}
	}
	return b
}

func send(c net.Conn, q query) {
	b := q.wire()
	if c.RemoteAddr().Network() == "tcp" {
		b = append(be.AppendUint16(nil, uint16(len(b))), b...)
	}
	must(c.SetDeadline(time.Now().Add(timeout)))
	n, err := c.Write(b)
	must(err)
	check(n == len(b), "short query write")
}

// The fixture has exactly one uncompressed A question.
func questionEnd(b []byte) int {
	end := bytes.IndexByte(b[12:], 0) + 12
	check(end > 12 && end+5 <= len(b), "bad question %x", b)
	return end + 5
}

func answer(up *net.UDPConn, q query, beforeReply func()) {
	b := make([]byte, 4096)
	must(up.SetReadDeadline(time.Now().Add(timeout)))
	n, peer, err := up.ReadFromUDP(b)
	must(err)
	b = b[:questionEnd(b[:n])]
	want := q.wire()
	check(bytes.EqualFold(b[12:], want[12:questionEnd(want)]), "unexpected upstream query %x for %s", b, q.name)
	if beforeReply != nil {
		beforeReply()
	}
	copy(b[2:12], []byte{0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0})
	b = append(b, 0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 120, 0, 4, 192, 0, 2, 42)
	if q.wantTTL != 0 {
		be.PutUint32(b[len(b)-10:], q.wantTTL)
	}
	_, err = up.WriteToUDP(b, peer)
	must(err)
}

// Names in these synthetic replies may use backward compression pointers.
func nameAt(b []byte, pos int) (string, int) {
	var labels []string
	next := 0
	for i := 0; i < 16; i++ {
		n := int(b[pos])
		if n == 0 {
			if next == 0 {
				next = pos + 1
			}
			return strings.Join(labels, "."), next
		}
		if n&0xc0 == 0xc0 {
			if next == 0 {
				next = pos + 2
			}
			ref := int(be.Uint16(b[pos:]) & 0x3fff)
			check(ref < pos, "bad pointer in %x", b)
			pos = ref
			continue
		}
		check(n <= 63, "bad label in %x", b)
		labels = append(labels, string(b[pos+1:pos+1+n]))
		pos += 1 + n
	}
	panic("excessive name compression")
}

func checkPacket(q query, b []byte, failed bool) {
	want := q.wire()
	end := questionEnd(want)
	check(len(b) >= end && bytes.Equal(b[:2], want[:2]) && b[2]&0x81 == 0x80|want[2] &&
		b[3]&0x10 == want[3] && be.Uint16(b[4:]) == 1 && bytes.Equal(b[12:end], want[12:end]),
		"ID, QR, RD, CD or question mismatch for %+v: %x", q, b)
	if failed {
		check(b[3]&15 == 2 && be.Uint32(b[6:]) == 0 && bytes.Equal(b[10:12], want[10:12]),
			"bad SERVFAIL for %+v: %x", q, b)
		if q.edns {
			check(len(b) == end+11 && bytes.Equal(b[end:end+3], []byte{0, 0, 41}) &&
				bytes.Equal(b[end+5:], want[end+5:]), "bad OPT or DO bit: %x", b)
		} else {
			check(len(b) == end, "unexpected data: %x", b)
		}
		return
	}
	check(b[3]&15 == 0, "bad rcode for %+v: %x", q, b)
	owner, pos := nameAt(b, end)
	check(strings.EqualFold(owner, q.name), "bad answer owner in %x", b)
	if strings.EqualFold(q.name, "alias.test") {
		check(be.Uint16(b[6:]) == 2 && be.Uint32(b[pos:]) == 0x50001, "expected CNAME and A: %x", b)
		target, next := nameAt(b, pos+10)
		check(strings.EqualFold(target, "target.test") && next == pos+10+int(be.Uint16(b[pos+8:])), "bad CNAME: %x", b)
		owner, pos = nameAt(b, next)
		check(strings.EqualFold(owner, target), "bad CNAME target owner: %x", b)
	} else {
		check(be.Uint16(b[6:]) == 1, "missing answer for %+v: %x", q, b)
	}
	rr := b[pos:]
	check(len(rr) >= 14 && be.Uint32(rr) == 0x10001 && be.Uint32(rr[4:]) > 0 &&
		bytes.Equal(rr[8:14], []byte{0, 4, 192, 0, 2, 42}), "bad A record %x", rr)
	if q.wantTTL != 0 {
		check(be.Uint32(rr[4:]) == q.wantTTL, "wrong TTL for %s: %x", q.name, rr)
	}
}

func receive(dir string, c net.Conn, q query) {
	b := make([]byte, 4096)
	if c.RemoteAddr().Network() == "tcp" {
		_, err := io.ReadFull(c, b[:2])
		must(err)
		b = make([]byte, be.Uint16(b))
		_, err = io.ReadFull(c, b)
		must(err)
	} else {
		n, err := c.Read(b)
		must(err)
		b = b[:n]
	}
	ip, _, err := net.SplitHostPort(c.RemoteAddr().String())
	must(err)
	candidate := read(filepath.Join(dir, fmt.Sprintf("%s-%d.wire", ip, q.id)))
	checkPacket(q, candidate, false)
	checkPacket(q, b, ip == veto)
	check(ip == veto || bytes.Equal(b, candidate), "wire changed after callback: %x vs %x", b, candidate)
}

// Neither an empty question section nor a truncated question may turn into
// an invented root question on veto. A decoded header still carries RD/CD.
func malformed(c net.Conn, id byte, questions byte, rcode byte) {
	must(c.SetDeadline(time.Now().Add(timeout)))
	_, err := c.Write([]byte{0, id, 1, 16, 0, questions, 0, 0, 0, 0, 0, 0})
	must(err)
	b := make([]byte, 512)
	n, err := c.Read(b)
	must(err)
	check(n == 12 && b[0] == 0 && b[1] == id && b[2]&0x81 == 0x81 && b[3]&0x1f == 0x10|rcode &&
		be.Uint64(b[4:]) == 0, "unexpected malformed-query reply: %x", b[:n])
}

func exercise(dir, port string, up *net.UDPConn, stop func(func())) {
	dial := func(network, ip string) net.Conn {
		c, err := net.DialTimeout(network, ip+port, timeout)
		must(err)
		return c
	}
	udp := dial("udp", pass)
	defer udp.Close()
	bad := dial("udp", veto)
	defer bad.Close()
	malformed(bad, 80, 0, 2)
	malformed(udp, 81, 1, 1)
	for i, ip := range []string{pass, veto} {
		c := dial("udp", ip)
		defer c.Close()
		local := query{id: uint16(90 + i), name: "LoCal.test", rd: true, edns: true, do: true}
		send(c, local)
		receive(dir, c, local)
	}
	denied := dial("tcp", veto)
	defer denied.Close()
	alias := query{id: 95, name: "ALias.test", rd: true, cd: true}
	send(denied, alias)
	answer(up, query{name: "target.test"}, nil)
	receive(dir, denied, alias)

	warm := query{id: 101, name: "Warm.test", rd: true, edns: true}
	send(udp, warm)
	answer(up, warm, nil)
	receive(dir, udp, warm)

	for i, ip := range []string{pass, veto} {
		other := []string{veto, pass}[i]
		first := dial("udp", ip)
		defer first.Close()
		second := dial("tcp", other)
		defer second.Close()
		id := uint16(200 + i*10)
		a := query{id: id, name: fmt.Sprintf("MiX%d.test", i), rd: true, edns: true}
		b := query{id: id + 1, name: strings.ToLower(a.name), cd: true}
		if i == 1 {
			b.name = strings.ToUpper(a.name)
		}
		barrier := query{id: id + 2, name: "wArm.TEST", rd: true, cd: true, edns: true}
		send(first, a)
		answer(up, a, func() {
			// A later cache hit on the same TCP stream proves SmartDNS
			// consumed the second request while the first was outstanding.
			send(second, b)
			send(second, barrier)
			receive(dir, second, barrier)
		})
		receive(dir, first, a)
		receive(dir, second, b)
		cached := query{id: id + 3, name: strings.ToLower(a.name)}
		send(first, cached)
		receive(dir, first, cached)
	}
	// Do not answer the refresh until the client has received the stale TTL.
	stale := query{id: 300, name: "Stale.test", rd: true, wantTTL: 3}
	send(udp, stale)
	answer(up, stale, nil)
	receive(dir, udp, stale)
	time.Sleep(3200 * time.Millisecond)
	stale.id++
	stale.wantTTL = 30
	send(udp, stale)
	receive(dir, udp, stale)
	answer(up, query{name: stale.name}, nil)

	slow := query{id: 999, name: "Slow.test", rd: true}
	send(udp, slow)
	answer(up, slow, nil)
	stop(func() {
		// A callback waiting in the upstream worker must allow a second
		// callback in the listener thread before shutdown starts.
		local := query{id: 998, name: "local.test", rd: true}
		send(denied, local)
		receive(dir, denied, local)
	})
	must(up.SetReadDeadline(time.Now().Add(50 * time.Millisecond)))
	_, _, err := up.ReadFromUDP(make([]byte, 4096))
	e, ok := err.(net.Error)
	check(ok && e.Timeout(), "unexpected extra upstream query or socket error: %v", err)
}

func run(exe, plugin, mode string) {
	dir, err := os.MkdirTemp("", "reply-hook-")
	must(err)
	defer os.RemoveAll(dir)
	up, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.ParseIP(pass)})
	must(err)
	defer up.Close()
	listener, err := net.Listen("tcp4", pass+":0")
	must(err)
	port := fmt.Sprintf(":%d", listener.Addr().(*net.TCPAddr).Port)
	must(listener.Close())

	config := fmt.Sprintf(`bind 127.0.0.1%[1]s -group shared
bind-tcp 127.0.0.1%[1]s -group shared
bind 127.0.0.2%[1]s -group shared
bind-tcp 127.0.0.2%[1]s -group shared
server %[2]s -group shared
speed-check-mode none
response-mode fastest-response
address /local.test/192.0.2.42
cname /alias.test/target.test
domain-rules /target.test/ -response-mode first-ping
dualstack-ip-selection no
prefetch-domain no
rr-ttl-min 0
serve-expired yes
serve-expired-ttl 3600
serve-expired-reply-ttl 30
cache-size 256
cache-persist no
cache-file %[3]s/cache
log-file %[3]s/smartdns.log
log-console yes
log-level info
audit-enable no
`, port, up.LocalAddr(), dir)
	if mode != "missing" {
		config += "plugin " + plugin + "\n"
	}
	if mode == "multiple" {
		second := filepath.Join(dir, "second.so")
		must(os.WriteFile(second, read(plugin), 0700))
		config += "plugin " + second + "\n"
	}
	path := filepath.Join(dir, "probe.conf")
	must(os.WriteFile(path, []byte(config), 0600))
	log, err := os.Create(filepath.Join(dir, "console"))
	must(err)
	defer log.Close()
	cmd := exec.Command(exe, "-f", "-x", "-S", "-p", "-", "-c", path)
	cmd.Dir = dir
	cmd.Env = append(cmd.Environ(), "PROBE_MODE="+mode, "SMARTDNS_WORKDIR="+dir)
	cmd.Stdout, cmd.Stderr = log, log
	must(cmd.Start())
	done := make(chan struct{})
	go func() { _ = cmd.Wait(); close(done) }()
	defer func() {
		select {
		case <-done:
		default:
			_ = cmd.Process.Kill()
			<-done
		}
		if failure := recover(); failure != nil {
			fmt.Fprintf(os.Stderr, "%s: %s\n", mode, read(log.Name()))
			panic(failure)
		}
	}()
	wait := func() {
		select {
		case <-done:
		case <-time.After(timeout):
			panic("SmartDNS did not exit")
		}
	}
	console := func() string { return string(read(log.Name())) }
	if mode != "normal" {
		wait()
		check(cmd.ProcessState.ExitCode() > 0, "expected startup failure, got %v", cmd.ProcessState)
		marker := "required reply hook is missing"
		if mode == "multiple" {
			marker = "multiple reply hooks registered"
			check(strings.Count(console(), "probe: duplicate rejected") == 2, "both plugin owners must initialize")
		}
		if mode == "fail" {
			marker = "init plugin"
			check(strings.Contains(console(), "probe: failing after registration"), "fixture did not register")
		}
		if mode == "unregistered" {
			check(strings.Contains(console(), "probe: unregistered"), "fixture did not load")
		}
		check(strings.Contains(console(), marker), "missing diagnostic %q", marker)
		return
	}

	await(func() bool {
		select {
		case <-done:
			panic("early SmartDNS exit")
		default:
		}
		if !strings.Contains(console(), "probe: duplicate rejected") {
			return false
		}
		c, err := net.DialTimeout("tcp", pass+port, 100*time.Millisecond)
		if err != nil {
			return false
		}
		c.Close()
		return true
	}, "SmartDNS startup")
	exercise(dir, port, up, func(concurrent func()) {
		await(func() bool { return strings.Contains(console(), "probe: entered") }, "delayed callback")
		concurrent()
		must(cmd.Process.Signal(syscall.SIGTERM))
		await(func() bool { return strings.Contains(console(), "stop smartdns by signal") }, "SIGTERM handling")
		must(os.WriteFile(filepath.Join(dir, "release"), nil, 0600))
		wait()
		check(cmd.ProcessState.Success(), "shutdown: %v", cmd.ProcessState)
		out := console()
		returned := strings.Index(out, "probe: returning")
		check(returned >= 0 && strings.Index(out, "probe: exit") > returned, "plugin unloaded before callback returned")
		wires, err := filepath.Glob(filepath.Join(dir, "*.wire"))
		must(err)
		// Two malformed, two static, one alias, one warmup, two rounds of
		// four, two stale-cache queries and two overlapping callbacks.
		check(len(wires) == 18, "expected one callback per recipient, got %v", wires)
	})
}

func main() {
	check(len(os.Args) == 3, "usage: ./probe ./smartdns ./probe.so")
	exe, err := filepath.Abs(os.Args[1])
	must(err)
	plugin, err := filepath.Abs(os.Args[2])
	must(err)
	for _, mode := range []string{"missing", "unregistered", "fail", "multiple", "normal"} {
		run(exe, plugin, mode)
		fmt.Println("PASS", mode)
	}
}
