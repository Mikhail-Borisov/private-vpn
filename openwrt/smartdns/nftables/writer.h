#ifndef SMARTDNS_NFT_WRITER_H
#define SMARTDNS_NFT_WRITER_H

#include "nft.h"

int writer_start(const struct policy *policy);
int writer_submit(const struct update *update);
// Call only after the host has drained callbacks, before freeing the policy.
void writer_stop(void);

#endif
