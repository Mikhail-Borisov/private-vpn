#include "wire.h"

#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>

static uint8_t wire[4096];
static size_t len;
static struct address out[NFTDNS_MAX_ADDRS];

static void start(uint8_t qtype)
{
    const uint8_t question[] = {
        0, 1, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0,
        1, 'A', 4, 't', 'e', 's', 't', 0, 0, qtype, 0, 1
    };
    memcpy(wire, question, sizeof(question));
    len = sizeof(question);
}

static void answer(char owner, unsigned type, uint32_t ttl, const uint8_t *data, size_t size)
{
    const uint8_t header[] = {
        1, owner, 0xc0, 14, 0, type, 0, 1, ttl >> 24, ttl >> 16, ttl >> 8, ttl, size >> 8, size
    };
    assert(len + sizeof(header) + size <= sizeof(wire));
    memcpy(wire + len, header, sizeof(header));
    len += sizeof(header);
    memcpy(wire + len, data, size);
    len += size;
    wire[7]++;
}

static int collect(void)
{
    return collect_addresses(wire, len, "a.TEST.", wire[21], out);
}

static void aliases(void)
{
    start(1);
    const uint8_t ip[] = {192, 0, 2, 9}, other[] = {198, 51, 100, 2};
    const uint8_t b[] = {1, 'b', 0xc0, 14}, c[] = {1, 'C', 0xc0, 14};
    answer('c', 1, 30, ip, 4);
    answer('c', 1, 70000, ip, 4);
    answer('c', 1, 1, ip, 4);
    answer('x', 1, 90, other, 4);
    answer('b', 5, 5, c, sizeof(c));
    answer('a', 5, 10, b, sizeof(b));
    answer('c', 1, 90, other, 4);
    wire[7]--;
    wire[11] = 1; // Additional section, even though the owner matches.
    assert(collect() == 1 && out[0].size == 4 && out[0].ttl == 70000);
    assert(!memcmp(out[0].bytes, ip, 4));
    assert(collect_addresses(wire, len, "x.test", 1, out) == -EBADMSG);
    assert(collect_addresses(wire, len, "a.test", 28, out) == -EBADMSG);
    wire[7]++;
    wire[11] = 0;
    assert(collect() == 2);
    assert(collect_addresses(wire, len - 1, "a.test", 1, out) == -EBADMSG);
    wire[2] |= 2;
    assert(collect() == 0);
    wire[2] = 0x81;
    wire[3] |= 3;
    assert(collect() == 0);

    start(1);
    answer('a', 1, 30, ip, 4);
    answer('a', 5, 10, b, sizeof(b));
    assert(collect() == -EBADMSG);
    start(28);
    answer('a', 5, 10, b, sizeof(b));
    answer('A', 1, 30, ip, 4);
    assert(collect() == -EBADMSG);
}

static void question_types(void)
{
    start(1);
    const uint8_t ip[] = {192, 0, 2, 2}, ip6[16] = {0x20, 1, 0xd, 0xb8};
    answer('a', 28, INT32_MAX, ip6, 16);
    answer('a', 1, 0x80000001u, ip, 4);
    assert(collect() == 1 && out[0].size == 4 && out[0].ttl == 0);
    wire[21] = 28;
    assert(collect() == 1 && out[0].size == 16 && out[0].ttl == INT32_MAX);
    wire[21] = 255;
    assert(collect() == 2);
    wire[21] = 16;
    assert(collect() == 0);
}

static void edns(void)
{
    start(1);
    const uint8_t ip[] = {192, 0, 2, 2};
    answer('a', 1, 90, ip, 4);
    answer('x', 1, 60, ip, 4);
    wire[7]--;
    wire[9] = 1;
    const uint8_t opt[] = {0, 0, 41, 4, 208, 0, 0, 0x80, 0, 0, 4, 0, 12, 0, 0};
    size_t pos = len;
    memcpy(wire + len, opt, sizeof(opt));
    len += sizeof(opt);
    wire[11] = 1;
    assert(collect() == 1);
    wire[pos + 5] = 1;
    assert(collect() == 0);
    wire[pos + 5] = 0;
    wire[len - 1] = 1;
    assert(collect() == -EBADMSG);
    wire[len - 1] = 0;
    assert(collect_addresses(wire, len - 1, "a.test", 1, out) == -EBADMSG);
    memcpy(wire + len, opt, sizeof(opt));
    len += sizeof(opt);
    wire[11] = 2;
    assert(collect() == -EBADMSG);
}

static void service_hints(void)
{
    uint8_t params[] = {
        0, 1, 0,
        0, 3, 0, 2, 1, 187,
        0, 4, 0, 8, 203, 0, 113, 1, 10, 0, 0, 1,
        0, 6, 0, 16, 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1
    };
    start(64);
    answer('x', 65, 500, params, sizeof(params));
    answer('a', 64, 20, params, sizeof(params));
    assert(collect() == 2 && out[0].ttl == 20 && out[1].ttl == 20);
    wire[21] = 65;
    assert(collect() == 0);
    answer('a', 65, 60, params, sizeof(params));
    assert(collect() == 2 && out[0].size == 4 && out[0].ttl == 60);
    assert(out[1].size == 16 && out[1].ttl == 60 && out[1].bytes[15] == 1);
    params[1] = 0;
    answer('a', 65, 100, params, sizeof(params));
    assert(collect() == 2 && out[0].ttl == 60);
    params[1] = 1;
    params[12] = 7;
    answer('a', 65, 100, params, sizeof(params));
    assert(collect() == -EBADMSG);
}

static void limits(void)
{
    start(255);
    assert(collect() == 0);
    const uint8_t excluded[][4] = {
        {0}, {127, 0, 0, 1}, {10}, {172, 31}, {192, 168}, {169, 254}, {100, 64},
        {198, 18}, {198, 19, 255, 255}, {224}, {255}
    };
    const uint8_t excluded6[][16] = {{0}, {[15] = 1}, {0xfc}, {0xfe, 0x80}, {0xff}};
    for (size_t i = 0; i < sizeof(excluded) / 4; ++i)
        answer('a', 1, 60, excluded[i], 4);
    for (size_t i = 0; i < sizeof(excluded6) / 16; ++i)
        answer('a', 28, 60, excluded6[i], 16);
    assert(collect() == 0);
    uint8_t ip[] = {192, 0, 2, 0};
    for (unsigned i = 0; i < NFTDNS_MAX_ADDRS; ++i) {
        ip[3] = i;
        answer('a', 1, 0, ip, 4);
    }
    assert(collect() == NFTDNS_MAX_ADDRS && out[0].ttl == 0);
    ip[3] = 255;
    answer('a', 1, 1, ip, 4);
    assert(collect() == -E2BIG);
    start(1);
    const uint8_t self[] = {0xc0, 12};
    answer('a', 5, 1, self, sizeof(self));
    assert(collect() == -ELOOP);
    wire[len - 1] = len - 2;
    assert(collect() == -EBADMSG);
    start(28);
    answer('a', 28, 1, ip, 4);
    assert(collect() == -EBADMSG);
}

int main(void)
{
    aliases();
    question_types();
    edns();
    service_hints();
    limits();
    puts("wire tests passed");
    return 0;
}
