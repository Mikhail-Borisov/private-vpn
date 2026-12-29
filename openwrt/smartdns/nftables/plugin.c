#include "writer.h"

#include <arpa/inet.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "smartdns/dns_plugin.h"
#include "smartdns/dns_server.h"

static struct policy *policy;
static atomic_uint bypass, covered, failed, timeouts, pressure;
static atomic_long next_report;

static void report(int error, const char *event)
{
    char line[320];
    snprintf(line, sizeof(line),
             "nftables %s: %s; bypass=%u covered=%u failed=%u timeouts=%u capacity_errors=%u",
             event, error ? strerror(-error) : "ok", atomic_load(&bypass), atomic_load(&covered),
             atomic_load(&failed), atomic_load(&timeouts), atomic_load(&pressure));
    smartdns_plugin_log(error ? SMARTDNS_LOG_ERROR : SMARTDNS_LOG_INFO,
                        __FILE__, __LINE__, __func__, line);
}

static int on_reply(struct dns_request *request, const unsigned char *wire, int len)
{
    struct update u;
    u.deadline = deadline_after(policy_deadline_ms(policy));
    const char *domain = dns_server_request_get_domain(request);
    int rc = policy_lookup(policy, dns_server_request_get_local_addr(request), domain, &u.target);
    if (!rc && u.target) {
        int n = len <= 0 ? -EBADMSG :
                collect_addresses(wire, len, domain, dns_server_request_get_qtype(request), u.addresses);
        if (n > 0) {
            u.count = n;
            rc = writer_submit(&u);
            if (!rc) {
                atomic_fetch_add(&covered, 1);
                return 0;
            }
        } else {
            rc = n;
        }
    }
    if (!rc) {
        atomic_fetch_add(&bypass, 1);
        return 0;
    }
    atomic_fetch_add(&failed, 1);
    if (rc == -ETIMEDOUT)
        atomic_fetch_add(&timeouts, 1);
    if (rc == -ENOSPC || rc == -ENFILE)
        atomic_fetch_add(&pressure, 1);
    long now = (long)u.deadline.tv_sec;
    long next = atomic_load(&next_report);
    if (now >= next && atomic_compare_exchange_strong(&next_report, &next, now + 30))
        report(rc, "reply veto");
    return rc;
}

unsigned int dns_plugin_api_version(void)
{
    return SMARTDNS_PLUGIN_API_VERSION;
}

int dns_plugin_init(struct dns_plugin *plugin)
{
    // Multiple paths can refer to the same loaded shared object.
    if (policy)
        return -1;
    const char **args = dns_plugin_get_argv(plugin);
    if (dns_plugin_get_argc(plugin) != 2 || !args || !args[1] || args[1][0] != '/') {
        report(-EINVAL, "expected one absolute policy path");
        return -1;
    }
    int rc = policy_load(args[1], &policy);
    if (!rc) {
        rc = writer_start(policy);
        if (!rc) {
            if (!smartdns_register_reply_hook_v1(plugin, on_reply)) {
                report(0, "ready");
                return 0;
            }
            writer_stop();
            rc = -EBUSY;
        }
    }
    report(rc, "initialization failed");
    policy_free(policy);
    policy = NULL;
    return -1;
}

int dns_plugin_exit(struct dns_plugin *plugin)
{
    (void)plugin;
    if (policy) {
        writer_stop();
        policy_free(policy);
        policy = NULL;
        report(0, "stopped");
    }
    return 0;
}
