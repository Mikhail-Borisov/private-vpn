#include "writer.h"

#include <errno.h>
#include <pthread.h>
#include <string.h>

// A nonblocking netlink send can still wait inside the kernel for a commit.
// Keep the one in-flight copy here so a client can time out independently.
// The worker holds no request, wire or caller-owned address pointers.
static struct update job;
static enum { IDLE, PENDING, DONE, ABANDONED, STOPPING } state;
static int result;
static pthread_t worker;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed;

static void *run(void *arg)
{
    const struct policy *policy = arg;
    pthread_mutex_lock(&lock);
    for (;;) {
        while (state == IDLE || state == DONE)
            pthread_cond_wait(&changed, &lock);
        if (state == PENDING) {
            pthread_mutex_unlock(&lock);
            int rc = remaining_ms(job.deadline) ? nft_apply(policy, &job) : -ETIMEDOUT;
            pthread_mutex_lock(&lock);
            result = rc;
        }
        if (state == STOPPING)
            break;
        state = state == ABANDONED ? IDLE : DONE;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&lock);
    nft_close();
    return NULL;
}

int writer_start(const struct policy *policy)
{
    int rc = nft_check(policy);
    if (rc)
        return rc;
    pthread_condattr_t attr;
    rc = pthread_condattr_init(&attr);
    if (rc)
        return -rc;
    rc = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    if (!rc)
        rc = pthread_cond_init(&changed, &attr);
    pthread_condattr_destroy(&attr);
    if (rc)
        return -rc;
    state = IDLE;
    rc = pthread_create(&worker, NULL, run, (void *)policy);
    if (rc)
        pthread_cond_destroy(&changed);
    return -rc;
}

int writer_submit(const struct update *u)
{
    if (!u->count || u->count > NFTDNS_MAX_ADDRS)
        return -EINVAL;
    pthread_mutex_lock(&lock);
    int rc = 0;
    while (state != IDLE && !rc)
        rc = pthread_cond_timedwait(&changed, &lock, &u->deadline);
    if (rc || !remaining_ms(u->deadline)) {
        pthread_mutex_unlock(&lock);
        return rc ? -rc : -ETIMEDOUT;
    }
    job.target = u->target;
    job.deadline = u->deadline;
    job.count = u->count;
    memcpy(job.addresses, u->addresses, u->count * sizeof(u->addresses[0]));
    state = PENDING;
    pthread_cond_broadcast(&changed);
    while (state == PENDING && !rc)
        rc = pthread_cond_timedwait(&changed, &lock, &u->deadline);
    int outcome = rc ? -rc : remaining_ms(u->deadline) ? result : -ETIMEDOUT;
    state = state == PENDING ? ABANDONED : IDLE;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    return outcome;
}

void writer_stop(void)
{
    pthread_mutex_lock(&lock);
    state = STOPPING;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    pthread_join(worker, NULL);
    pthread_cond_destroy(&changed);
}
