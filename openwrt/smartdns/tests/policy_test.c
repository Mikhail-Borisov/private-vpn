#include "policy.h"

#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define BASE "table fw4\nlistener 127.0.0.1\n"
#define RULE "rule 127.0.0.1 "

static char path[] = "/tmp/smartdns-policy-XXXXXX";

static struct policy *load(const char *data, size_t len, int expected)
{
    FILE *file = fopen(path, "wb");
    assert(file);
    assert(fwrite(data, 1, len, file) == len);
    assert(!fclose(file));
    struct policy *p = NULL;
    int result = policy_load(path, &p);
    assert(result == expected);
    assert((p != NULL) == (result == 0));
    return p;
}

static struct sockaddr_storage local(const char *ip)
{
    struct sockaddr_storage storage = {0};
    if (strchr(ip, ':')) {
        struct sockaddr_in6 *addr = (struct sockaddr_in6 *)&storage;
        addr->sin6_family = AF_INET6;
        assert(inet_pton(AF_INET6, ip, &addr->sin6_addr) == 1);
    } else {
        struct sockaddr_in *addr = (struct sockaddr_in *)&storage;
        addr->sin_family = AF_INET;
        assert(inet_pton(AF_INET, ip, &addr->sin_addr) == 1);
    }
    return storage;
}

static void check(const struct policy *p, const char *ip, const char *domain, int expected,
                  const struct target *target)
{
    struct sockaddr_storage addr = local(ip);
    const struct target sentinel = {0};
    const struct target *actual = &sentinel;
    assert(policy_lookup(p, (const struct sockaddr *)&addr, domain, &actual) == expected);
    assert(actual == target);
}

static void test_lookup(void)
{
    const char data[] = "# policy\r\n" BASE
                        "listener ::1\nlistener 127.0.0.2\n"
                        RULE "Example.org. vpn4 vpn6 # comment\r\n"
                        RULE "www.example.org alt4 alt6\n"
                        RULE "WWW.example.ORG. vpn4 vpn6\n"
                        RULE "example.org alt4 alt6\n"
                        "rule 0:0:0:0:0:0:0:1 example.org alt4 alt6";
    struct policy *p = load(data, sizeof(data) - 1, 0);
    assert(!strcmp(policy_table(p), "fw4"));
    assert(policy_grace_ms(p) == 2000);
    assert(policy_deadline_ms(p) == 50);
    assert(policy_target_count(p) == 2);
    const struct target *vpn = policy_target_at(p, 0), *alt = policy_target_at(p, 1);
    assert(vpn && !strcmp(vpn->v4, "vpn4") && !strcmp(vpn->v6, "vpn6"));
    assert(alt && !strcmp(alt->v4, "alt4") && !strcmp(alt->v6, "alt6"));
    assert(!policy_target_at(p, 2));
    const char *ip = "127.0.0.1";
    check(p, ip, "EXAMPLE.org", 0, vpn);
    check(p, ip, "_service._tcp.example.org.", 0, vpn);
    check(p, ip, "*.example.org.", 0, vpn);
    check(p, ip, "*.elsewhere.net.", 0, NULL);
    check(p, ip, "WwW.Example.org.", 0, alt);
    check(p, ip, "x.www.example.org", 0, alt);
    check(p, ip, "badexample.org", 0, NULL);
    check(p, ip, "example.org.com", 0, NULL);
    check(p, ip, ".", 0, NULL);
    check(p, ip, "bad..example.org", -EINVAL, NULL);
    check(p, ip, "example.org..", -EINVAL, NULL);
    check(p, "::1", "example.org", 0, alt);
    check(p, "127.0.0.2", "example.org", 0, NULL);
    check(p, "127.0.0.3", "unknown.org", -EADDRNOTAVAIL, NULL);
    check(p, "::2", "example.org", -EADDRNOTAVAIL, NULL);
    policy_free(p);
}

static void test_limits(void)
{
    const char data[] = BASE "grace-ms 1020\ndeadline-ms 1000\n";
    struct policy *p = load(data, sizeof(data) - 1, 0);
    assert(policy_grace_ms(p) == 1020 && policy_deadline_ms(p) == 1000);
    assert(!policy_target_count(p));
    policy_free(p);

    char name[256], config[512];
    memset(name, 'a', sizeof(name));
    name[63] = name[127] = name[191] = '.';
    name[253] = '.';
    name[254] = '\0';
    int len = snprintf(config, sizeof(config), BASE RULE "%s a b\n", name);
    p = load(config, len, 0);
    check(p, "127.0.0.1", name, 0, policy_target_at(p, 0));
    name[253] = 'a';
    check(p, "127.0.0.1", name, -EINVAL, NULL);
    policy_free(p);

    char oversized[1025];
    memset(oversized, '#', sizeof(oversized));
    load(oversized, sizeof(oversized), -E2BIG);
    const char binary[] = BASE "\0hidden";
    load(binary, sizeof(binary) - 1, -EINVAL);
}

static void test_invalid(void)
{
    const char *invalid[] = {
        "", "listener ::1", "table fw4", "table 4fw\nlistener ::1",
        BASE "table other", BASE "listener localhost", BASE "listener ::1 extra",
        BASE "grace-ms 1\ngrace-ms 1", BASE "deadline-ms +1", BASE "grace-ms 2ms",
        BASE "unknown x", BASE RULE ". a b", BASE RULE "a..b a b", BASE RULE "*.org a b",
        BASE RULE "0123456789012345678901234567890123456789012345678901234567890123 a b",
        BASE RULE "a x", BASE RULE "a x y z", BASE RULE "a a;a b", BASE RULE "a x x",
        BASE RULE "a x y\n" RULE "b z x", BASE RULE "a x y\n" RULE "b y z",
    };
    for (size_t i = 0; i < sizeof(invalid) / sizeof(invalid[0]); i++)
        load(invalid[i], strlen(invalid[i]), -EINVAL);

    const char *range[] = {BASE "grace-ms 60001", BASE "deadline-ms 0", BASE "grace-ms 69",
                           BASE "grace-ms 1019\ndeadline-ms 1000", BASE "grace-ms 0",
                           BASE "deadline-ms 1001", BASE "deadline-ms 18446744073709551616"};
    for (size_t i = 0; i < sizeof(range) / sizeof(range[0]); i++)
        load(range[i], strlen(range[i]), -ERANGE);
    const char missing[] = BASE "rule ::1 example.org x y";
    load(missing, sizeof(missing) - 1, -EADDRNOTAVAIL);
    const char duplicate[] = BASE "listener ::1\nlistener 0:0:0:0:0:0:0:1";
    load(duplicate, sizeof(duplicate) - 1, -EEXIST);
}

static void test_large_policy(void)
{
    FILE *file = fopen(path, "w");
    assert(file);
    assert(fputs(BASE, file) >= 0);
    for (int i = 19999; i >= 0; i--)
        assert(fprintf(file, RULE "host%05d.example set4 set6\n", i) > 0);
    assert(!fclose(file));
    struct policy *p = NULL;
    assert(!policy_load(path, &p));
    assert(policy_target_count(p) == 1);
    const struct target *target = policy_target_at(p, 0);
    check(p, "127.0.0.1", "host00000.example", 0, target);
    check(p, "127.0.0.1", "a.host12345.example", 0, target);
    check(p, "127.0.0.1", "host19999.example", 0, target);
    check(p, "127.0.0.1", "host20000.example", 0, NULL);
    policy_free(p);
}

int main(void)
{
    int fd = mkstemp(path);
    assert(fd >= 0);
    assert(!close(fd));
    test_lookup();
    test_limits();
    test_invalid();
    test_large_policy();
    assert(!unlink(path));
    puts("policy tests passed");
    return 0;
}
