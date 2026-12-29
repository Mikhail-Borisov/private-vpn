# SmartDNS nftables reply provider

Build `sdp.so` against the [patched host](../README.md) and its matching
headers. Load it only with a trusted policy and the ability to manage
nftables in the intended network namespace (`CAP_NET_ADMIN`). No shell, nft
CLI, external service or userspace address database is needed at runtime.

## Configuration

Create the table and sets before starting SmartDNS. This example is for a
test namespace. A firewall owner should keep the sets across normal reloads.

```nft
table inet learned {
    set video4 { type ipv4_addr; flags timeout; size 65536; }
    set video6 { type ipv6_addr; flags timeout; size 65536; }
    set work4  { type ipv4_addr; flags timeout; size 32768; }
    set work6  { type ipv6_addr; flags timeout; size 32768; }
}
```

In the SmartDNS configuration, use dedicated listener addresses and one
absolute path to the policy file. UDP and TCP on the same local address
share the same assignment.

```text
bind 127.0.0.1:6053
bind-tcp 127.0.0.1:6053
bind 127.0.0.2:6053
bind-tcp 127.0.0.2:6053
plugin /usr/lib/smartdns/sdp.so /etc/smartdns/learn.conf
```

Example `learn.conf`

```text
table learned
grace-ms 2000
deadline-ms 50

listener 127.0.0.1
listener 127.0.0.2
rule 127.0.0.1 example.org video4 video6
rule 127.0.0.1 work.example.org work4 work6
rule 127.0.0.2 example.org work4 work6
```

- Declare each IPv4 or IPv6 listener before its rules. Use the local
  destination address SmartDNS sees. Restrict access to each listener in
  the firewall. A forwarder that hides the original ingress must select a
  separate listener per routing configuration.
- Each rule maps one ASCII domain suffix to an IPv4 and IPv6 set. Use
  A-labels for internationalized names. Case and one trailing dot are
  ignored. Longest matching label suffix wins, then file order. A named
  service matching the default egress can still need a rule to override a
  CIDR. An unmatched question on a declared listener bypasses learning.
  An undeclared listener gets `SERVFAIL`.
- Use one `table` directive. Names start with a letter or underscore and
  contain ASCII letters, digits or underscores, up to 255 bytes. Only
  plain, capacity-limited, timed address sets in the `inet` family are
  accepted. Use distinct names for different families. A token starting
  with `#` begins a comment. Limits are 1,024 bytes per line, 64 listeners,
  256 distinct pairs and one million rules.
- Both timer directives are optional. The defaults above give each
  callback 50 ms, including queueing, and add 2 s to the delivered TTL
  for processing and delivery. The deadline can be 1–1,000 ms. Grace must
  exceed the deadline by at least 20 ms for timer rounding and may be at
  most 60,000 ms. Keep the default margin unless measured otherwise.

## What happens on a reply

1. Match the original listener and question. Parse the final IN Answer
   section for A, AAAA or ServiceMode SVCB/HTTPS address hints of the
   requested type. ANY accepts all four. Follow in-message CNAMEs and
   ignore unrelated records and additional section glue. A follow-up
   DNS question is evaluated on its own name. Negative, error, truncated
   and empty replies create no entries.
2. Apply the [router address exclusions](../../ru-direct/refresh-cidrs.sh).
   This skips local, sinkhole and benchmarking ranges and accepts IPv6
   global unicast in `2000::/3`. Synthetic public addresses cannot be
   distinguished from genuine answers. Exclude those names from policy.
   Cap processing at 256 answers, 16 CNAME hops, 64 compression jumps per
   name and 64 distinct addresses. Reject malformed relevant replies or
   exceeded limits. Keep the longest address or hint TTL per key, since
   clients can cache the target independently of its alias.
3. One worker reads the ruleset generation, verifies each used set and
   checks the remaining kernel lifetime of every key. It skips longer
   lifetimes and commits all required additions and renewals together.
   Both timeout and expiration are explicit. A generation change invalidates
   earlier reads. Even a read-only decision rechecks the generation.
4. Wait for the kernel's batch-end acknowledgement before releasing the
   answer. Failures, capacity errors and deadline overruns veto only this
   recipient. A late commit can still have succeeded. A new request reads
   the kernel again. The plugin never rolls back by deleting keys.
   The worker owns a copy of its one pending job and drains on shutdown.

## Operation and limits

Follow the [build and test procedure](../README.md#rebuild-and-test) on
every target kernel. The kernel probe checks same-TTL renewal, atomic
capacity failure, lost acknowledgements and intervening changes. The host
probe and provider probe run separately. Only run kernel probes in a fresh,
disconnected network namespace. The tests use isolated caches and mock
upstreams.

Check for the `nftables ready` log on startup at info level. Configuration
errors include line numbers on stderr. Error logs include aggregate counts
of bypassed, covered and failed replies, timeouts and capacity errors.
They omit query names and addresses and are rate limited to one veto log
per 30 seconds. A final summary is emitted at shutdown. Counters describe
hook outcomes. The host cannot confirm client delivery.

Keep this provider the only writer for its sets. Use a supervised restart
to replace the immutable policy. Coordinate resolver groups, listener
access, set names and ordered PBR rules as one configuration change.
Preserve compatible entries when restarting or rolling back. The provider
does not select DNS upstreams, create firewall rules or change established
flows. Two lists may contain the same IP. PBR must resolve that overlap by
explicit priority, with learned entries ahead of static CIDRs.

After state loss, a fresh, cached or stale answer repairs its own coverage.
A device can still have an older cached address or use another resolver.
Enforce mandatory egress restrictions independently of learned entries.
Deployment and rollback must account for clients that do not query again.
