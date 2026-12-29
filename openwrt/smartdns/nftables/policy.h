#ifndef SMARTDNS_NFTABLES_POLICY_H
#define SMARTDNS_NFTABLES_POLICY_H

#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>

struct policy;

struct target {
    const char *v4, *v6;
};

// The loaded policy owns all returned pointers and supports concurrent reads.
int policy_load(const char *path, struct policy **out);
void policy_free(struct policy *p);

// A declared listener with no matching suffix succeeds with *out == NULL.
// Unknown listeners and invalid inputs return a negative errno.
int policy_lookup(const struct policy *p, const struct sockaddr *local, const char *domain,
                  const struct target **out);
const char *policy_table(const struct policy *p);
uint32_t policy_grace_ms(const struct policy *p);
uint32_t policy_deadline_ms(const struct policy *p);
size_t policy_target_count(const struct policy *p);
const struct target *policy_target_at(const struct policy *p, size_t index);

#endif
