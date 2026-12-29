#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "smartdns/dns_plugin.h"
#include "smartdns/dns_server.h"

static int on_reply(struct dns_request *request, const unsigned char *packet, int len)
{
    const struct sockaddr *addr = dns_server_request_get_local_addr(request);
    if (!addr || addr->sa_family != AF_INET || len < 12)
        abort();
    const struct sockaddr_in *local = (const struct sockaddr_in *)addr;
    char ip[INET_ADDRSTRLEN], path[64];
    if (!inet_ntop(AF_INET, &local->sin_addr, ip, sizeof(ip)))
        abort();

    int id = dns_server_request_get_id(request);
    snprintf(path, sizeof(path), "%s-%d.wire", ip, id);
    // Each request ID is unique. Exclusive creation also catches duplicate calls.
    FILE *file = fopen(path, "wbx");
    if (!file || fwrite(packet, 1, len, file) != (size_t)len || fclose(file))
        abort();

    if (id == 999) {
        fprintf(stderr, "probe: entered\n");
        for (int i = 0; access("release", F_OK) != 0; i++) {
            if (i == 200)
                abort();
            usleep(10000);
        }
        fprintf(stderr, "probe: returning\n");
    }
    return strcmp(ip, "127.0.0.2") == 0;
}

unsigned int dns_plugin_api_version(void)
{
    return SMARTDNS_PLUGIN_API_VERSION;
}

int dns_plugin_init(struct dns_plugin *plugin)
{
    const char *mode = getenv("PROBE_MODE");
    if (!mode)
        return -1;
    if (strcmp(mode, "unregistered") == 0) {
        fprintf(stderr, "probe: unregistered\n");
        return 0;
    }
    if (smartdns_register_reply_hook_v1(plugin, on_reply) != 0)
        return -1;
    if (strcmp(mode, "fail") == 0) {
        fprintf(stderr, "probe: failing after registration\n");
        return -1;
    }
    if (smartdns_register_reply_hook_v1(plugin, on_reply) == 0)
        return -1;
    fprintf(stderr, "probe: duplicate rejected\n");
    return 0;
}

int dns_plugin_exit(struct dns_plugin *plugin)
{
    (void)plugin;
    fprintf(stderr, "probe: exit\n");
    return 0;
}
