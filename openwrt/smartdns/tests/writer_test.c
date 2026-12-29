#include "writer.h"

#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static atomic_int stalled, entered, calls;

int nft_check(const struct policy *p)
{
    (void)p;
    return 0;
}

void nft_close(void)
{
}

int nft_apply(const struct policy *p, const struct update *u)
{
    (void)p;
    atomic_fetch_add(&calls, 1);
    unsigned id = u->addresses[0].ttl;
    atomic_store(&entered, 1);
    while (atomic_load(&stalled))
        usleep(1000);
    assert(u->addresses[0].ttl == id);
    return id % 2 ? -ENOSPC : 0;
}

static void *submit(void *arg)
{
    unsigned id = *(unsigned *)arg;
    struct update u = {.count = 1, .deadline = deadline_after(2000)};
    u.addresses[0].ttl = id;
    assert(writer_submit(&u) == (id % 2 ? -ENOSPC : 0));
    return NULL;
}

int main(void)
{
    assert(!writer_start(NULL));
    atomic_store(&stalled, 1);
    struct update u = {.count = 1, .deadline = deadline_after(100)};
    struct timespec guard = deadline_after(1000);
    assert(writer_submit(&u) == -ETIMEDOUT);
    assert(atomic_load(&entered));
    // A second client times out waiting for the occupied slot. The worker
    // must own a copy of the first job and never report its success to us.
    u.addresses[0].ttl = 11;
    u.deadline = deadline_after(20);
    assert(writer_submit(&u) == -ETIMEDOUT);
    assert(remaining_ms(guard) && atomic_load(&calls) == 1);
    atomic_store(&stalled, 0);
    pthread_t clients[16];
    unsigned ids[16];
    for (unsigned i = 0; i < 16; ++i) {
        ids[i] = i;
        assert(!pthread_create(&clients[i], NULL, submit, &ids[i]));
    }
    for (unsigned i = 0; i < 16; ++i)
        assert(!pthread_join(clients[i], NULL));
    writer_stop();
    assert(atomic_load(&calls) == 17);
    puts("writer tests passed");
}
