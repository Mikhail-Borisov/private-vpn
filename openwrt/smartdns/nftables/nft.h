#ifndef SMARTDNS_NFT_H
#define SMARTDNS_NFT_H

#include "policy.h"
#include "wire.h"

#include <time.h>

// Only the writer owns the socket. All deadlines use CLOCK_MONOTONIC.
struct update {
    const struct target *target;
    struct timespec deadline;
    size_t count;
    struct address addresses[NFTDNS_MAX_ADDRS];
};

static inline struct timespec deadline_after(uint32_t ms)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    t.tv_nsec += (long)(ms % 1000) * 1000000;
    t.tv_sec += ms / 1000 + t.tv_nsec / 1000000000;
    t.tv_nsec %= 1000000000;
    return t;
}

static inline int remaining_ms(struct timespec deadline)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    int64_t ns = ((int64_t)deadline.tv_sec - now.tv_sec) * 1000000000 +
                 deadline.tv_nsec - now.tv_nsec;
    return ns <= 0 ? 0 : (int)((ns + 999999) / 1000000);
}

int nft_check(const struct policy *policy);
int nft_apply(const struct policy *policy, const struct update *update);
void nft_close(void);

#endif
