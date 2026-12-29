// Link with --wrap=recvfrom. The kernel processes actual requests in the
// fixture namespace. Only this test process changes what the writer sees.
#include "nft.h"

#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <linux/netfilter/nf_tables.h>
#include <linux/netfilter/nfnetlink.h>
#include <linux/netlink.h>
#include <net/if.h>
#include <stdio.h>
#include <string.h>

static enum { NORMAL, LOSE_ACK, BAD_SEQ, STALE_GENERATION } fault;
static unsigned commits;

ssize_t __real_recvfrom(int, void *, size_t, int, struct sockaddr *, socklen_t *);

ssize_t __wrap_recvfrom(int fd, void *buf, size_t size, int flags, struct sockaddr *peer, socklen_t *len)
{
    ssize_t n = __real_recvfrom(fd, buf, size, flags, peer, len);
    if (n < (ssize_t)NLMSG_HDRLEN || n > (ssize_t)size)
        return n;
    struct nlmsghdr *h = buf;
    if (fault == STALE_GENERATION &&
        h->nlmsg_type == ((NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_NEWGEN)) {
        // Simulate an intervening ruleset transaction, including on the
        // no-write path. Only the first generation read is changed.
        struct nfgenmsg *g = NLMSG_DATA(h);
        struct nlattr *a = (void *)(g + 1);
        assert(n >= (ssize_t)(NLMSG_HDRLEN + sizeof(*g) + NLA_HDRLEN + 4));
        assert((a->nla_type & NLA_TYPE_MASK) == NFTA_GEN_ID && a->nla_len == NLA_HDRLEN + 4);
        ((unsigned char *)(a + 1))[0] ^= 0x40;
        fault = NORMAL;
    }
    if (h->nlmsg_type != NLMSG_ERROR || n < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)))
        return n;
    const struct nlmsgerr *ack = NLMSG_DATA(h);
    if (ack->error || ack->msg.nlmsg_type != NFNL_MSG_BATCH_END)
        return n;
    ++commits;
    if (fault == BAD_SEQ)
        h->nlmsg_seq++;
    if (fault == LOSE_ACK) {
        errno = ETIMEDOUT;
        return -1;
    }
    return n;
}

static int apply(const struct policy *p, unsigned ip, unsigned ttl)
{
    struct update u = {
        .target = policy_target_at(p, 0), .deadline = deadline_after(1000), .count = 1,
        .addresses = {{.bytes = {192, 0, 2, ip}, .size = 4, .ttl = ttl}}
    };
    return nft_apply(p, &u);
}

int main(int argc, char **argv)
{
    struct if_nameindex *ifs = if_nameindex();
    assert(argc == 2 && ifs && ifs[0].if_name && !strcmp(ifs[0].if_name, "lo") && !ifs[1].if_index);
    if_freenameindex(ifs);
    struct policy *p = NULL;
    assert(!policy_load(argv[1], &p) && policy_target_count(p) == 1);
    assert(!nft_check(p));
    fault = LOSE_ACK;
    assert(apply(p, 81, 300) == -ETIMEDOUT && commits == 1);
    fault = NORMAL;
    assert(!apply(p, 81, 5) && commits == 1);
    fault = BAD_SEQ;
    assert(apply(p, 82, 300) == -EPROTO && commits == 2);
    fault = NORMAL;
    assert(!apply(p, 82, 5) && commits == 2);
    fault = STALE_GENERATION;
    assert(apply(p, 82, 5) == -EAGAIN && fault == NORMAL);
    fault = STALE_GENERATION;
    assert(apply(p, 83, 300) < 0 && fault == NORMAL && commits == 2);
    assert(!apply(p, 83, 5) && commits == 3);
    nft_close();
    policy_free(p);
    puts("kernel tests passed");
}
