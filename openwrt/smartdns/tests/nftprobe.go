// Build this file alone. Run ./nftprobe ./smartdns ./sdp.so ./kernel-test in
// a fresh Linux network namespace with only loopback up.
package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const timeout = 3 * time.Second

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

func nft(command string) string {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, "nft", command).CombinedOutput()
	check(err == nil, "nft %s: %v: %s", command, err, out)
	return string(out)
}

type fixture struct {
	up          *net.UDPConn
	addr, table string
	id          uint16
}

func (f *fixture) lookup(name string, fail bool, ips ...string) {
	f.query(name, fail, true, 30, ips...)
}

// For cache hits the upstream stays silent. Check the final client TTL.
func (f *fixture) query(name string, fail, upstream bool, ttl byte, ips ...string) {
	conn, err := net.DialTimeout("udp4", f.addr, timeout)
	must(err)
	defer conn.Close()
	deadline := time.Now().Add(timeout)
	must(conn.SetDeadline(deadline))
	must(f.up.SetReadDeadline(deadline))
	f.id++
	typ := byte(1)
	if strings.Contains(ips[0], ":") {
		typ = 28
	}
	be := binary.BigEndian
	q := be.AppendUint16(nil, f.id)
	q = append(q, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0)
	for _, label := range strings.Split(name, ".") {
		q = append(q, byte(len(label)))
		q = append(q, label...)
	}
	q = append(q, 0, 0, typ, 0, 1)
	_, err = conn.Write(q)
	must(err)

	b := make([]byte, 4096)
	if upstream {
		n, peer, err := f.up.ReadFromUDP(b)
		must(err)
		check(n >= len(q) && bytes.EqualFold(b[12:len(q)], q[12:]), "unexpected upstream question for %s: %x", name, b[:n])
		copy(b[2:12], []byte{0x81, 0x80, 0, 1, 0, byte(len(ips)), 0, 0, 0, 0})
		answer := b[:len(q)]
		for _, ip := range ips {
			raw := net.ParseIP(ip)
			if typ == 1 {
				raw = raw.To4()
			}
			answer = append(answer, 0xc0, 12, 0, typ, 0, 1, 0, 0, 0, ttl, 0, byte(len(raw)))
			answer = append(answer, raw...)
		}
		_, err = f.up.WriteToUDP(answer, peer)
		must(err)
	}
	n, err := conn.Read(b)
	must(err)
	b = b[:n]
	check(n >= len(q) && be.Uint16(b) == f.id && b[2]&0x80 != 0 && be.Uint16(b[4:]) == 1 &&
		bytes.Equal(b[12:len(q)], q[12:]), "bad response for %s: %x", name, b)
	if fail {
		check(b[3]&15 == 2 && n == len(q) && bytes.Equal(b[6:12], make([]byte, 6)), "expected empty SERVFAIL for %s: %x", name, b)
	} else {
		check(b[3]&15 == 0 && int(be.Uint16(b[6:])) == len(ips), "expected success for %s: %x", name, b)
		if !upstream && ttl == 30 {
			check(len(b) >= len(q)+10 && b[len(q)] == 0xc0 &&
				be.Uint32(b[len(q)+6:]) == uint32(ttl), "cache TTL mismatch for %s: %x", name, b)
		}
		for _, ip := range ips {
			raw := net.ParseIP(ip)
			if typ == 1 {
				raw = raw.To4()
			}
			check(bytes.Contains(b[len(q):], raw), "missing %s for %s: %x", ip, name, b)
		}
	}
	fmt.Println("PASS", name)
}

func (f *fixture) exercise() {
	v4 := "inet " + f.table + " main4"
	v6 := "inet " + f.table + " main6"
	empty := func(set string) {
		out := nft("list set " + set)
		check(!strings.Contains(out, "elements"), "unexpected entries: %s", out)
	}
	f.lookup("unrelated.test", false, "192.0.2.1")
	empty(v4)
	f.lookup("route.test", false, "2001:db8::1")
	nft("get element " + v6 + " { 2001:db8::1 }")
	nft("delete set " + v4)
	f.lookup("deleted.route.test", true, "192.0.2.2")
	nft("create set " + v4 + " { type ipv4_addr; flags timeout; size 1; }")
	f.lookup("full.route.test", true, "192.0.2.3", "192.0.2.4")
	empty(v4)
	nft("delete set " + v4)
	nft("create set " + v4 + " { type ipv4_addr; flags timeout; size 100; }")
	f.lookup("recovered.route.test", false, "192.0.2.3", "192.0.2.4")
	nft("get element " + v4 + " { 192.0.2.3 }")
	remaining := func(ip string) time.Duration {
		out := nft("get element " + v4 + " { " + ip + " }")
		_, rest, ok := strings.Cut(out, "expires ")
		check(ok, "missing expiration: %s", out)
		d, err := time.ParseDuration(strings.Fields(rest)[0])
		must(err)
		return d
	}
	time.Sleep(2100 * time.Millisecond)
	before := remaining("192.0.2.4")
	f.lookup("renew.route.test", false, "192.0.2.4")
	after := remaining("192.0.2.4")
	check(after > before && after > 30*time.Second && after <= 33*time.Second, "expected renewed TTL plus grace, got %s -> %s", before, after)
	nft("delete element " + v4 + " { 192.0.2.4 }")
	nft("add element " + v4 + " { 192.0.2.4 timeout 5m }")
	f.lookup("short.route.test", false, "192.0.2.4")
	check(remaining("192.0.2.4") > 4*time.Minute, "short TTL replaced longer lifetime")
	fmt.Println("PASS atomicity, learning and renewal")
	f.query("cache.route.test", false, true, 3, "192.0.2.8")
	nft("delete element " + v4 + " { 192.0.2.8 }")
	f.query("cache.route.test", false, false, 3, "192.0.2.8")
	check(remaining("192.0.2.8") > 2*time.Second, "cache hit did not repair coverage")
	time.Sleep(4100 * time.Millisecond)
	nft("flush set " + v4)
	f.query("cache.route.test", false, false, 30, "192.0.2.8")
	left := remaining("192.0.2.8")
	check(left > 31*time.Second && left <= 32*time.Second, "stale expiry %s", left)
	fmt.Println("PASS fresh and stale cache repair")
}

func (f *fixture) run(exe, dir, mode string) {
	log, err := os.Create(filepath.Join(dir, "console"))
	must(err)
	defer log.Close()
	cmd := exec.Command(exe, "-f", "-x", "-S", "-p", "-", "-c", filepath.Join(dir, "smartdns.conf"))
	cmd.Dir = dir
	cmd.Env = append(cmd.Environ(), "SMARTDNS_WORKDIR="+dir)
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
			out, _ := os.ReadFile(log.Name())
			fmt.Fprintf(os.Stderr, "%s: %s\n", mode, out)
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
	if mode != "valid" {
		wait()
		out, err := os.ReadFile(log.Name())
		must(err)
		check(cmd.ProcessState.ExitCode() > 0 && bytes.Contains(out, []byte("init plugin")), "expected plugin startup failure, got %v", cmd.ProcessState)
		fmt.Println("PASS rejected", mode)
		return
	}
	deadline := time.Now().Add(timeout)
	for {
		select {
		case <-done:
			panic("early SmartDNS exit")
		default:
		}
		c, err := net.DialTimeout("tcp4", f.addr, 100*time.Millisecond)
		if err == nil {
			c.Close()
			break
		}
		check(time.Now().Before(deadline), "startup timeout: %v", err)
		time.Sleep(10 * time.Millisecond)
	}
	f.exercise()
	must(cmd.Process.Signal(syscall.SIGTERM))
	wait()
	check(cmd.ProcessState.Success(), "shutdown: %v", cmd.ProcessState)
}

func main() {
	check(len(os.Args) == 4, "usage: ./nftprobe ./smartdns ./sdp.so ./kernel-test")
	interfaces, err := net.Interfaces()
	must(err)
	check(len(interfaces) == 1 && interfaces[0].Name == "lo" && interfaces[0].Flags&net.FlagLoopback != 0, "requires isolated network namespace with only lo")
	exe, err := filepath.Abs(os.Args[1])
	must(err)
	plugin, err := filepath.Abs(os.Args[2])
	must(err)
	tmp, err := filepath.Abs(os.TempDir())
	must(err)
	dir, err := os.MkdirTemp(tmp, "nftprobe")
	must(err)
	defer os.RemoveAll(dir)
	up, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.ParseIP("127.0.0.1")})
	must(err)
	defer up.Close()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	must(err)
	f := fixture{up: up, addr: listener.Addr().String(), table: filepath.Base(dir)}
	must(listener.Close())
	policy := filepath.Join(dir, "policy.conf")
	config := fmt.Sprintf(`bind %[1]s
bind-tcp %[1]s
server %[2]s
speed-check-mode none
response-mode fastest-response
dualstack-ip-selection no
rr-ttl-min 0
prefetch-domain no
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
plugin %[4]s %[5]s
`, f.addr, up.LocalAddr(), dir, plugin, policy)
	must(os.WriteFile(filepath.Join(dir, "smartdns.conf"), []byte(config), 0600))
	nft("create table inet " + f.table)
	defer nft("delete table inet " + f.table)
	v6 := "inet " + f.table + " main6"
	nft("create set inet " + f.table + " main4 { type ipv4_addr; flags timeout; size 100; }")
	nft("create set " + v6 + " { type ipv6_addr; flags timeout; size 100; }")
	f.run(exe, dir, "missing config")
	nft("delete set " + v6)
	rules := fmt.Sprintf(`table %s
listener 127.0.0.1
rule 127.0.0.1 route.test main4 main6
grace-ms 2000
deadline-ms 50
`, f.table)
	must(os.WriteFile(policy, []byte(rules), 0600))
	f.run(exe, dir, "missing set")
	nft("create set " + v6 + " { type ipv4_addr; flags timeout; size 100; }")
	f.run(exe, dir, "wrong family")
	nft("delete set " + v6)
	nft("create set " + v6 + " { type ipv6_addr; size 100; }")
	f.run(exe, dir, "untimed set")
	nft("delete set " + v6)
	nft("create set " + v6 + " { type ipv6_addr; flags timeout; }")
	f.run(exe, dir, "unbounded set")
	nft("delete set " + v6)
	nft("create set " + v6 + " { type ipv6_addr; flags timeout; size 100; }")
	// Two different paths can share one library's static state.
	copyPath, linkPath := filepath.Join(dir, "copy.so"), filepath.Join(dir, "link.so")
	data, err := os.ReadFile(plugin)
	must(err)
	must(os.WriteFile(copyPath, data, 0700))
	must(os.Link(copyPath, linkPath))
	duplicate := strings.Replace(config, plugin, copyPath, 1) + "plugin " + linkPath + " " + policy + "\n"
	must(os.WriteFile(filepath.Join(dir, "smartdns.conf"), []byte(duplicate), 0600))
	f.run(exe, dir, "duplicate library")
	must(os.WriteFile(filepath.Join(dir, "smartdns.conf"), []byte(config), 0600))
	f.run(exe, dir, "valid")

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	test := exec.CommandContext(ctx, os.Args[3], policy)
	test.Stdout, test.Stderr = os.Stdout, os.Stderr
	must(test.Run())
}
