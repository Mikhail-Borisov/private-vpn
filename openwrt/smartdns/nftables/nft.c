#include "nft.h"

#include <arpa/inet.h>
#include <endian.h>
#include <errno.h>
#include <linux/netfilter/nf_tables.h>
#include <linux/netfilter/nfnetlink.h>
#include <linux/netlink.h>
#include <poll.h>
#include <string.h>
#include <unistd.h>

#define NFT_MSG(op) ((NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_##op)
#define HEADER (NLMSG_HDRLEN + sizeof(struct nfgenmsg))

// One table name, one set name (each <= 255 bytes), one key and two timers.
struct message {
    _Alignas(struct nlmsghdr) unsigned char data[640];
};
static unsigned char batch[(NFTDNS_MAX_ADDRS + 2) * sizeof(struct message)];
static int fd = -1;
static uint32_t sequence;

static int open_socket(void)
{
    if (fd >= 0)
        return 0;
    fd = socket(AF_NETLINK, SOCK_RAW | SOCK_NONBLOCK | SOCK_CLOEXEC, NETLINK_NETFILTER);
    if (fd < 0)
        return -errno;
    struct sockaddr_nl kernel = {.nl_family = AF_NETLINK};
    if (connect(fd, (struct sockaddr *)&kernel, sizeof(kernel)))
        return -errno;
    return 0;
}

void nft_close(void)
{
    if (fd >= 0)
        close(fd);
    fd = -1;
}

static struct nlmsghdr *start(struct message *m, unsigned type, unsigned flags)
{
    memset(m, 0, sizeof(*m));
    struct nlmsghdr *h = (void *)m->data;
    h->nlmsg_len = HEADER;
    h->nlmsg_type = type;
    h->nlmsg_flags = NLM_F_REQUEST | flags;
    h->nlmsg_seq = ++sequence;
    struct nfgenmsg *g = NLMSG_DATA(h);
    if (type == NFNL_MSG_BATCH_BEGIN || type == NFNL_MSG_BATCH_END)
        g->res_id = htons(NFNL_SUBSYS_NFTABLES);
    else
        g->nfgen_family = 1; // NFPROTO_INET
    return h;
}

static int attr(struct nlmsghdr *h, unsigned type, const void *value, size_t len)
{
    size_t n = NLA_HDRLEN + len;
    if (len > sizeof(struct message) || h->nlmsg_len + NLA_ALIGN(n) > sizeof(struct message))
        return -EMSGSIZE;
    struct nlattr *a = (void *)((unsigned char *)h + h->nlmsg_len);
    a->nla_type = type;
    a->nla_len = n;
    if (len)
        memcpy(a + 1, value, len);
    h->nlmsg_len += NLA_ALIGN(n);
    return 0;
}

static void finish(struct nlmsghdr *h, unsigned offset)
{
    struct nlattr *a = (void *)((unsigned char *)h + offset);
    a->nla_len = h->nlmsg_len - offset;
}

static int element(struct nlmsghdr *h, const char *table, const char *set, const struct address *ip,
                   uint64_t ms)
{
    if (attr(h, NFTA_SET_ELEM_LIST_TABLE, table, strlen(table) + 1) ||
        attr(h, NFTA_SET_ELEM_LIST_SET, set, strlen(set) + 1))
        return -EMSGSIZE;
    unsigned list = h->nlmsg_len;
    if (attr(h, NFTA_SET_ELEM_LIST_ELEMENTS | NLA_F_NESTED, NULL, 0) ||
        attr(h, NFTA_LIST_ELEM | NLA_F_NESTED, NULL, 0) ||
        attr(h, NFTA_SET_ELEM_KEY | NLA_F_NESTED, NULL, 0) ||
        attr(h, NFTA_DATA_VALUE, ip->bytes, ip->size))
        return -EMSGSIZE;
    finish(h, list + 2 * NLA_HDRLEN);
    if (ms) {
        // Repeating only TIMEOUT can leave the old expiration in place.
        uint64_t timer = htobe64(ms);
        if (attr(h, NFTA_SET_ELEM_TIMEOUT, &timer, sizeof(timer)) ||
            attr(h, NFTA_SET_ELEM_EXPIRATION, &timer, sizeof(timer)))
            return -EMSGSIZE;
    }
    finish(h, list + NLA_HDRLEN);
    finish(h, list);
    return 0;
}

struct reply {
    _Alignas(struct nlmsghdr) unsigned char data[4096];
};

static int exchange(const void *data, size_t len, const struct nlmsghdr *request,
                    struct timespec deadline, struct reply *reply)
{
    if (!remaining_ms(deadline))
        return -ETIMEDOUT;
    ssize_t n = send(fd, data, len, 0);
    if (n != (ssize_t)len)
        return n < 0 ? -errno : -EIO;
    struct pollfd p = {.fd = fd, .events = POLLIN};
    for (;;) {
        int wait = remaining_ms(deadline);
        if (!wait)
            return -ETIMEDOUT;
        int rc = poll(&p, 1, wait);
        if (rc < 0 && errno == EINTR)
            continue;
        if (rc <= 0)
            return rc ? -errno : -ETIMEDOUT;
        break;
    }
    struct sockaddr_nl peer = {0};
    socklen_t addrlen = sizeof(peer);
    struct reply ack;
    if (!reply)
        reply = &ack;
    n = recvfrom(fd, reply->data, sizeof(reply->data), MSG_TRUNC, (struct sockaddr *)&peer, &addrlen);
    if (n < 0)
        return -errno;
    const struct nlmsghdr *h = (const void *)reply->data;
    if (addrlen != sizeof(peer) || peer.nl_family != AF_NETLINK || peer.nl_pid || peer.nl_groups ||
        n < (ssize_t)NLMSG_HDRLEN || n > (ssize_t)sizeof(*reply) || h->nlmsg_len != n)
        return -EPROTO;
    if (h->nlmsg_type == NLMSG_ERROR) {
        if (n < (ssize_t)NLMSG_LENGTH(sizeof(struct nlmsgerr)))
            return -EPROTO;
        const struct nlmsgerr *err = NLMSG_DATA(h);
        // A failed batch can report the offending operation or the begin marker.
        if (err->error < 0 && request->nlmsg_type == NFNL_MSG_BATCH_END)
            return err->error;
        if (h->nlmsg_seq != request->nlmsg_seq || err->msg.nlmsg_seq != request->nlmsg_seq ||
            err->msg.nlmsg_type != request->nlmsg_type)
            return -EPROTO;
        if (err->error < 0)
            return err->error;
        return !err->error && request->nlmsg_type == NFNL_MSG_BATCH_END ? 0 : -EPROTO;
    }
    int gen = request->nlmsg_type == NFT_MSG(GETGEN);
    unsigned expected = gen ? NFT_MSG(NEWGEN) :
                        request->nlmsg_type == NFT_MSG(GETSET) ? NFT_MSG(NEWSET) : NFT_MSG(NEWSETELEM);
    if (reply == &ack || h->nlmsg_seq != request->nlmsg_seq || h->nlmsg_type != expected ||
        n < (ssize_t)HEADER || ((struct nfgenmsg *)NLMSG_DATA(h))->nfgen_family != (gen ? 0 : 1))
        return -EPROTO;
    return 0;
}

static const struct nlattr *find_attr(const void *data, size_t len, unsigned type)
{
    const unsigned char *p = data;
    while (len >= NLA_HDRLEN) {
        const struct nlattr *a = (const void *)p;
        size_t n = NLA_ALIGN(a->nla_len);
        if (a->nla_len < NLA_HDRLEN || n > len)
            return NULL;
        if ((a->nla_type & NLA_TYPE_MASK) == type)
            return a;
        p += n;
        len -= n;
    }
    return NULL;
}

static const struct nlattr *field(const struct reply *r, unsigned type)
{
    const struct nlmsghdr *h = (const void *)r->data;
    return find_attr(r->data + HEADER, h->nlmsg_len - HEADER, type);
}

static const struct nlattr *child(const struct nlattr *a, unsigned type)
{
    return a ? find_attr(a + 1, a->nla_len - NLA_HDRLEN, type) : NULL;
}

static int equals(const struct nlattr *a, const void *data, size_t size)
{
    return a && a->nla_len == NLA_HDRLEN + size && !memcmp(a + 1, data, size);
}

static uint32_t number(const struct nlattr *a)
{
    uint32_t v;
    if (!a || a->nla_len != NLA_HDRLEN + sizeof(v))
        return 0;
    memcpy(&v, a + 1, sizeof(v));
    return ntohl(v);
}

static int check_set(const char *table, const char *set, int ipv6, struct timespec deadline)
{
    struct message m;
    struct nlmsghdr *h = start(&m, NFT_MSG(GETSET), 0);
    if (attr(h, NFTA_SET_TABLE, table, strlen(table) + 1) ||
        attr(h, NFTA_SET_NAME, set, strlen(set) + 1))
        return -EMSGSIZE;
    struct reply r;
    int rc = exchange(h, h->nlmsg_len, h, deadline, &r);
    if (rc)
        return rc;
    // nft userspace datatype IDs for ipv4_addr and ipv6_addr are 7 and 8.
    if (!equals(field(&r, NFTA_SET_TABLE), table, strlen(table) + 1) ||
        !equals(field(&r, NFTA_SET_NAME), set, strlen(set) + 1) ||
        number(field(&r, NFTA_SET_FLAGS)) != NFT_SET_TIMEOUT ||
        number(field(&r, NFTA_SET_KEY_LEN)) != (ipv6 ? 16u : 4u) ||
        number(field(&r, NFTA_SET_KEY_TYPE)) != (ipv6 ? 8u : 7u) ||
        !number(child(field(&r, NFTA_SET_DESC), NFTA_SET_DESC_SIZE)))
        return -EINVAL;
    return 0;
}

int nft_check(const struct policy *policy)
{
    struct timespec deadline = deadline_after(3000);
    int rc = open_socket();
    for (size_t i = 0; !rc && i < policy_target_count(policy); ++i) {
        const struct target *target = policy_target_at(policy, i);
        rc = check_set(policy_table(policy), target->v4, 0, deadline);
        if (!rc)
            rc = check_set(policy_table(policy), target->v6, 1, deadline);
    }
    nft_close();
    return rc;
}

static int lifetime(const char *table, const char *set, const struct address *ip,
                    struct timespec deadline, uint64_t *left)
{
    struct message m;
    struct nlmsghdr *h = start(&m, NFT_MSG(GETSETELEM), 0);
    int rc = element(h, table, set, ip, 0);
    if (rc)
        return rc;
    struct reply r;
    rc = exchange(h, h->nlmsg_len, h, deadline, &r);
    if (rc == -ENOENT) {
        *left = 0;
        return 0;
    }
    if (rc)
        return rc;
    const struct nlattr *item = child(field(&r, NFTA_SET_ELEM_LIST_ELEMENTS), NFTA_LIST_ELEM);
    const struct nlattr *key = child(item, NFTA_SET_ELEM_KEY);
    const struct nlattr *timer = child(item, NFTA_SET_ELEM_EXPIRATION);
    if (!equals(field(&r, NFTA_SET_ELEM_LIST_TABLE), table, strlen(table) + 1) ||
        !equals(field(&r, NFTA_SET_ELEM_LIST_SET), set, strlen(set) + 1) ||
        !equals(child(key, NFTA_DATA_VALUE), ip->bytes, ip->size) ||
        !timer || timer->nla_len != NLA_HDRLEN + sizeof(*left))
        return -EPROTO;
    memcpy(left, timer + 1, sizeof(*left));
    *left = be64toh(*left);
    return 0;
}

static int generation(struct timespec deadline, uint32_t *gen)
{
    struct message m;
    struct nlmsghdr *h = start(&m, NFT_MSG(GETGEN), 0);
    struct reply r;
    int rc = exchange(h, h->nlmsg_len, h, deadline, &r);
    if (rc)
        return rc;
    *gen = number(field(&r, NFTA_GEN_ID));
    return *gen ? 0 : -EPROTO;
}

static int commit(const struct policy *policy, const struct update *u)
{
    // Bind every read (including skipped writes) to the ruleset generation.
    // A concurrent flush or replacement must invalidate this transaction.
    uint32_t gen;
    int rc = generation(u->deadline, &gen);
    if (rc)
        return rc;
    const char *table = policy_table(policy);
    int checked[2] = {0};
    struct message m;
    struct nlmsghdr *h = start(&m, NFNL_MSG_BATCH_BEGIN, 0);
    uint32_t id = htonl(gen);
    if (attr(h, NFNL_BATCH_GENID, &id, sizeof(id)))
        return -EMSGSIZE;
    const size_t begin = h->nlmsg_len;
    size_t used = begin;
    memcpy(batch, h, used);
    for (size_t i = 0; i < u->count; ++i) {
        const struct address *ip = &u->addresses[i];
        int ipv6 = ip->size == 16;
        const char *set = ipv6 ? u->target->v6 : u->target->v4;
        // A firewall reload may have replaced the set since startup.
        if (!checked[ipv6]) {
            rc = check_set(table, set, ipv6, u->deadline);
            if (rc)
                return rc;
            checked[ipv6] = 1;
        }
        uint64_t left;
        rc = lifetime(table, set, ip, u->deadline, &left);
        if (rc)
            return rc;
        uint64_t ms = (uint64_t)ip->ttl * 1000 + policy_grace_ms(policy);
        if (left >= ms)
            continue;
        h = start(&m, NFT_MSG(NEWSETELEM), NLM_F_CREATE);
        rc = element(h, table, set, ip, ms);
        if (rc || used + h->nlmsg_len + HEADER > sizeof(batch))
            return -EMSGSIZE;
        memcpy(batch + used, h, h->nlmsg_len);
        used += h->nlmsg_len;
    }
    if (used == begin) {
        uint32_t current;
        rc = generation(u->deadline, &current);
        if (rc)
            return rc;
        return current == gen ? 0 : -EAGAIN;
    }
    // Only END requests a positive ACK. nfnetlink sends it after successful
    // commit. Any operation error, missing ACK or wrong sequence vetoes DNS.
    h = start(&m, NFNL_MSG_BATCH_END, NLM_F_ACK);
    memcpy(batch + used, h, h->nlmsg_len);
    return exchange(batch, used + h->nlmsg_len, h, u->deadline, NULL);
}

int nft_apply(const struct policy *policy, const struct update *update)
{
    int rc = open_socket();
    if (!rc)
        rc = commit(policy, update);
    // A missing ACK does not imply rollback. Discard any late messages and
    // let the next request read the actual deadlines through a new socket.
    if (rc)
        nft_close();
    return rc;
}
