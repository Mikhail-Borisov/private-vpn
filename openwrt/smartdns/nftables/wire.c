#include "wire.h"

#include <errno.h>
#include <string.h>

enum { A = 1, CNAME = 5, AAAA = 28, OPT = 41, SVCB = 64, HTTPS = 65, ANY = 255 };

static unsigned u16(const uint8_t *p)
{
    return (p[0] << 8) | p[1];
}

// Keep label lengths so an embedded dot or NUL cannot change name equality.
struct name {
    uint8_t data[255];
    size_t len;
};

static uint8_t fold(uint8_t ch)
{
    return ch >= 'A' && ch <= 'Z' ? ch + ('a' - 'A') : ch;
}

static int read_name(const uint8_t *wire, size_t limit, size_t *pos, struct name *name, int compressed)
{
    size_t p = *pos;
    unsigned jumps = 0;
    name->len = 0;
    while (p < limit) {
        unsigned n = wire[p++];
        if ((n & 0xc0) == 0xc0) {
            if (!compressed || p == limit || jumps == 64)
                return -EBADMSG;
            size_t offset = ((n & 63) << 8) | wire[p];
            if (offset < 12 || offset >= p - 1)
                return -EBADMSG;
            if (!jumps++)
                *pos = p + 1;
            limit = p - 1;
            p = offset;
            continue;
        }
        if (n > 63 || n > limit - p || name->len + n + 1 > sizeof(name->data))
            return -EBADMSG;
        name->data[name->len++] = n;
        if (!n) {
            if (!jumps)
                *pos = p;
            return 0;
        }
        for (unsigned i = 0; i < n; ++i)
            name->data[name->len++] = fold(wire[p++]);
    }
    return -EBADMSG;
}

static int matches(const struct name *question, const char *domain)
{
    size_t p = 0;
    while (question->data[p]) {
        unsigned n = question->data[p++];
        for (unsigned i = 0; i < n; ++i) {
            if (!*domain || *domain == '.' || fold(*domain++) != question->data[p++])
                return 0;
        }
        if (question->data[p] && *domain++ != '.')
            return 0;
    }
    return !*domain || (*domain == '.' && !domain[1]);
}

static int routable(const uint8_t *ip, unsigned size)
{
    if (size == 16)
        return (ip[0] & 0xe0) == 0x20; // Global unicast only, excluding mapped IPv4.
    return ip[0] && ip[0] != 10 && ip[0] != 127 && ip[0] < 224 &&
           !(ip[0] == 100 && (ip[1] & 0xc0) == 64) &&
           !(ip[0] == 169 && ip[1] == 254) &&
           !(ip[0] == 172 && (ip[1] & 0xf0) == 16) &&
           !(ip[0] == 192 && ip[1] == 168) &&
           !(ip[0] == 198 && (ip[1] & 0xfe) == 18);
}

static int add(struct address *out, int count, const uint8_t *ip, unsigned size, uint32_t ttl)
{
    if (!routable(ip, size))
        return count;
    for (int i = 0; i < count; ++i) {
        if (out[i].size == size && !memcmp(out[i].bytes, ip, size)) {
            if (ttl > out[i].ttl)
                out[i].ttl = ttl;
            return count;
        }
    }
    if (count == NFTDNS_MAX_ADDRS)
        return -E2BIG;
    out[count] = (struct address){.size = size, .ttl = ttl};
    memcpy(out[count].bytes, ip, size);
    return count + 1;
}

static int hints(struct address *out, int count, const uint8_t *wire, size_t p, size_t end, uint32_t ttl)
{
    if (end - p < 3)
        return -EBADMSG;
    unsigned priority = u16(wire + p);
    p += 2;
    struct name target;
    // RFC 9460 forbids compression in TargetName and ignores params in AliasMode.
    if (read_name(wire, end, &p, &target, 0))
        return -EBADMSG;
    if (!priority)
        return count;
    int previous = -1;
    while (p < end) {
        if (end - p < 4)
            return -EBADMSG;
        int key = u16(wire + p);
        unsigned len = u16(wire + p + 2);
        p += 4;
        if (key <= previous || len > end - p)
            return -EBADMSG;
        previous = key;
        if (key == 4 || key == 6) {
            unsigned size = key == 4 ? 4 : 16;
            if (!len || len % size)
                return -EBADMSG;
            for (unsigned i = 0; i < len; i += size) {
                count = add(out, count, wire + p + i, size, ttl);
                if (count < 0)
                    return count;
            }
        }
        p += len;
    }
    return count;
}

// Only OPT can affect the decision outside the Answer section.
static int extended_rcode(const uint8_t *wire, size_t len, size_t p)
{
    unsigned authority = u16(wire + 8), additional = u16(wire + 10);
    int seen = 0, rcode = 0;
    for (unsigned i = 0; i < authority + additional; ++i) {
        struct name owner;
        size_t start = p;
        if (read_name(wire, len, &p, &owner, 1) || len - p < 10)
            return -EBADMSG;
        unsigned type = u16(wire + p), size = u16(wire + p + 8);
        size_t data = p + 10;
        if (size > len - data)
            return -EBADMSG;
        if (type == OPT) {
            if (i < authority || seen || wire[start] != 0)
                return -EBADMSG;
            seen = 1;
            rcode = wire[p + 4];
            for (size_t j = 0; j < size;) {
                if (size - j < 4 || u16(wire + data + j + 2) > size - j - 4)
                    return -EBADMSG;
                j += 4 + u16(wire + data + j + 2);
            }
        }
        p = data + size;
    }
    return p == len ? rcode : -EBADMSG;
}

int collect_addresses(const unsigned char *wire, size_t len, const char *domain, int qtype,
                      struct address *out)
{
    if (!wire || !domain || !out || len < 12 || len > UINT16_MAX)
        return -EBADMSG;
    unsigned answers = u16(wire + 6);
    if ((u16(wire + 2) & 0xfa0f) != 0x8000 || !answers)
        return 0;
    size_t start = 12;
    struct name current;
    if (u16(wire + 4) != 1 || read_name(wire, len, &start, &current, 1) ||
        len - start < 4 || !matches(&current, domain) || (int)u16(wire + start) != qtype)
        return -EBADMSG;
    if (u16(wire + start + 2) != 1 ||
        (qtype != A && qtype != AAAA && qtype != SVCB && qtype != HTTPS && qtype != ANY))
        return 0;
    if (answers > 256)
        return -E2BIG;
    start += 4;

    // Rescan only for aliases. This handles out-of-order answers without storing
    // an expanded name per record. The hop limit also bounds cyclic replies.
    int count = 0;
    for (unsigned hop = 0; hop <= 16; ++hop) {
        struct name alias = {0};
        int has_data = 0;
        size_t p = start;
        for (unsigned i = 0; i < answers; ++i) {
            struct name owner;
            if (read_name(wire, len, &p, &owner, 1) || len - p < 10)
                return -EBADMSG;
            unsigned type = u16(wire + p), cls = u16(wire + p + 2);
            uint32_t ttl = ((uint32_t)u16(wire + p + 4) << 16) | u16(wire + p + 6);
            if (ttl > INT32_MAX)
                ttl = 0; // RFC 2181 section 8
            unsigned size = u16(wire + p + 8);
            p += 10;
            if (size > len - p)
                return -EBADMSG;
            size_t data = p;
            p += size;
            if (cls != 1 || owner.len != current.len || memcmp(owner.data, current.data, owner.len))
                continue;
            if (type == CNAME) {
                if (has_data || alias.len || read_name(wire, p, &data, &alias, 1) || data != p)
                    return -EBADMSG;
                continue;
            }
            if (type != A && type != AAAA && type != SVCB && type != HTTPS)
                continue;
            if (alias.len)
                return -EBADMSG;
            has_data = 1;
            if (qtype != ANY && (int)type != qtype)
                continue;
            // Clients can cache the target independently of the alias TTL.
            if (type == A || type == AAAA) {
                if (size != (type == A ? 4u : 16u))
                    return -EBADMSG;
                count = add(out, count, wire + data, size, ttl);
            } else {
                count = hints(out, count, wire, data, p, ttl);
            }
            if (count < 0)
                return count;
        }
        if (!hop) {
            int rc = extended_rcode(wire, len, p);
            if (rc)
                return rc < 0 ? rc : 0;
        }
        if (!alias.len)
            return count;
        current = alias;
    }
    return -ELOOP;
}
