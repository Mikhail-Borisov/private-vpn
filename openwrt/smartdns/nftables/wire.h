#ifndef NFTDNS_WIRE_H
#define NFTDNS_WIRE_H

#include <stddef.h>
#include <stdint.h>

#define NFTDNS_MAX_ADDRS 64

struct address {
    uint8_t bytes[16];
    uint8_t size;
    uint32_t ttl;
};

// Supply NFTDNS_MAX_ADDRS slots. Discard the entire result on negative errno.
int collect_addresses(const unsigned char *wire, size_t len, const char *domain, int qtype,
                      struct address *out);

#endif
