#include "policy.h"

#include <arpa/inet.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_RULES 1000000
#define MAX_LISTENERS 64
#define MAX_TARGETS 256
#define MAX_LINE 1024
#define MAX_NAME 255
#define MAX_DOMAIN 253

struct rule {
    char *suffix;
    uint32_t order, target;
};

struct listener {
    int family;
    unsigned char address[16];
    struct rule *rules;
    size_t count, capacity;
};

struct policy {
    char table[MAX_NAME + 1];
    uint32_t grace_ms, deadline_ms, rule_count;
    struct listener listeners[MAX_LISTENERS];
    struct target targets[MAX_TARGETS];
    size_t listener_count, target_count;
};

const char *policy_table(const struct policy *p)
{
    return p->table;
}

uint32_t policy_grace_ms(const struct policy *p)
{
    return p->grace_ms;
}

uint32_t policy_deadline_ms(const struct policy *p)
{
    return p->deadline_ms;
}

size_t policy_target_count(const struct policy *p)
{
    return p->target_count;
}

const struct target *policy_target_at(const struct policy *p, size_t index)
{
    return index < p->target_count ? &p->targets[index] : NULL;
}

void policy_free(struct policy *p)
{
    if (!p)
        return;
    for (size_t i = 0; i < p->listener_count; i++) {
        struct listener *l = &p->listeners[i];
        for (size_t j = 0; j < l->count; j++)
            free(l->rules[j].suffix);
        free(l->rules);
    }
    for (size_t i = 0; i < p->target_count; i++) {
        free((void *)p->targets[i].v4);
        free((void *)p->targets[i].v6);
    }
    free(p);
}

static int valid_identifier(const char *s)
{
    const char *letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_";
    return *s && strchr(letters, *s) && strlen(s) <= MAX_NAME &&
           s[strspn(s, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_0123456789")] == '\0';
}

static int normalize(const char *name, char *out, int configured)
{
    size_t len = strnlen(name, MAX_DOMAIN + 2);
    if (len && name[len - 1] == '.')
        len--;
    if (!len || len > MAX_DOMAIN)
        return -EINVAL;

    size_t label = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = name[i];
        if (c == '.') {
            if (!label)
                return -EINVAL;
            label = 0;
        } else {
            if (++label > 63)
                return -EINVAL;
            if (c >= 'A' && c <= 'Z')
                c += 'a' - 'A';
            // Configuration uses ASCII hostnames. An actual DNS question
            // may have other label bytes before a configured suffix.
            if (configured && !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' && c != '_')
                return -EINVAL;
        }
        out[i] = c;
    }
    out[len] = '\0';
    return label ? 0 : -EINVAL;
}

static size_t find_listener(const struct policy *p, int family, const void *address)
{
    size_t len = family == AF_INET ? 4 : 16;
    for (size_t i = 0; i < p->listener_count; i++) {
        const struct listener *l = &p->listeners[i];
        if (l->family == family && !memcmp(l->address, address, len))
            return i;
    }
    return p->listener_count;
}

static int compare_rules(const void *left, const void *right)
{
    const struct rule *a = left, *b = right;
    int result = strcmp(a->suffix, b->suffix);
    // qsort is unstable. Keep the first configured rule at the lower bound.
    return result ? result : (a->order > b->order) - (a->order < b->order);
}

int policy_lookup(const struct policy *p, const struct sockaddr *local, const char *domain,
                  const struct target **out)
{
    if (!out)
        return -EINVAL;
    *out = NULL;
    if (!p || !local || !domain)
        return -EINVAL;
    const void *address;
    if (local->sa_family == AF_INET)
        address = &((const struct sockaddr_in *)local)->sin_addr;
    else if (local->sa_family == AF_INET6)
        address = &((const struct sockaddr_in6 *)local)->sin6_addr;
    else
        return -EAFNOSUPPORT;

    size_t index = find_listener(p, local->sa_family, address);
    if (index == p->listener_count)
        return -EADDRNOTAVAIL;
    const struct listener *l = &p->listeners[index];
    if (!l->count || !*domain || !strcmp(domain, "."))
        return 0;

    char name[MAX_DOMAIN + 1];
    if (normalize(domain, name, 0))
        return -EINVAL;
    const char *suffix = name;
    for (;;) {
        size_t lo = 0, hi = l->count;
        while (lo < hi) {
            size_t mid = lo + (hi - lo) / 2;
            if (strcmp(l->rules[mid].suffix, suffix) < 0)
                lo = mid + 1;
            else
                hi = mid;
        }
        if (lo < l->count && !strcmp(l->rules[lo].suffix, suffix)) {
            *out = &p->targets[l->rules[lo].target];
            return 0;
        }
        const char *dot = strchr(suffix, '.');
        if (!dot)
            return 0;
        suffix = dot + 1;
    }
}

static int target_index(struct policy *p, const char *v4, const char *v6)
{
    if (!valid_identifier(v4) || !valid_identifier(v6) || !strcmp(v4, v6))
        return -EINVAL;
    for (size_t i = 0; i < p->target_count; i++) {
        const struct target *t = &p->targets[i];
        if (!strcmp(t->v4, v6) || !strcmp(t->v6, v4))
            return -EINVAL;
        if (!strcmp(t->v4, v4) && !strcmp(t->v6, v6))
            return (int)i;
    }
    if (p->target_count == MAX_TARGETS)
        return -E2BIG;
    size_t index = p->target_count++;
    struct target *t = &p->targets[index];
    t->v4 = strdup(v4);
    t->v6 = strdup(v6);
    return t->v4 && t->v6 ? (int)index : -ENOMEM;
}

static int add_rule(struct policy *p, struct listener *l, char **args)
{
    char name[MAX_DOMAIN + 1];
    if (normalize(args[2], name, 1))
        return -EINVAL;
    if (p->rule_count == MAX_RULES)
        return -E2BIG;
    int index = target_index(p, args[3], args[4]);
    if (index < 0)
        return index;
    if (l->count == l->capacity) {
        size_t capacity = l->capacity ? l->capacity * 2 : 16;
        struct rule *rules = realloc(l->rules, capacity * sizeof(*rules));
        if (!rules)
            return -ENOMEM;
        l->rules = rules;
        l->capacity = capacity;
    }
    char *suffix = strdup(name);
    if (!suffix)
        return -ENOMEM;
    l->rules[l->count++] = (struct rule){suffix, p->rule_count++, (uint32_t)index};
    return 0;
}

static int milliseconds(const char *s, uint32_t *value, uint32_t min, uint32_t max)
{
    if (*value != UINT32_MAX || s[strspn(s, "0123456789")])
        return -EINVAL;
    unsigned long n = strtoul(s, NULL, 10);
    if (n < min || n > max)
        return -ERANGE;
    *value = (uint32_t)n;
    return 0;
}

static int parse_line(struct policy *p, char *line)
{
    char *args[5], *save;
    size_t n = 0;
    const char *space = " \t\r";
    for (char *word = strtok_r(line, space, &save); word; word = strtok_r(NULL, space, &save)) {
        if (*word == '#')
            break;
        if (n == 5)
            return -EINVAL;
        args[n++] = word;
    }
    if (!n)
        return 0;
    if (n == 2 && !strcmp(args[0], "table")) {
        if (*p->table || !valid_identifier(args[1]))
            return -EINVAL;
        strcpy(p->table, args[1]);
        return 0;
    }
    if (n == 2 && !strcmp(args[0], "grace-ms"))
        return milliseconds(args[1], &p->grace_ms, 0, 60000);
    if (n == 2 && !strcmp(args[0], "deadline-ms"))
        return milliseconds(args[1], &p->deadline_ms, 1, 1000);
    if (!((n == 2 && !strcmp(args[0], "listener")) || (n == 5 && !strcmp(args[0], "rule"))))
        return -EINVAL;

    unsigned char address[16] = {0};
    int family = strchr(args[1], ':') ? AF_INET6 : AF_INET;
    if (inet_pton(family, args[1], address) != 1)
        return -EINVAL;
    size_t i = find_listener(p, family, address);
    if (n == 5)
        return i == p->listener_count ? -EADDRNOTAVAIL : add_rule(p, &p->listeners[i], args);
    if (i != p->listener_count)
        return -EEXIST;
    if (i == MAX_LISTENERS)
        return -E2BIG;
    struct listener *l = &p->listeners[p->listener_count++];
    l->family = family;
    memcpy(l->address, address, sizeof(address));
    return 0;
}

int policy_load(const char *path, struct policy **out)
{
    if (!out)
        return -EINVAL;
    *out = NULL;
    if (!path)
        return -EINVAL;
    struct policy *p = calloc(1, sizeof(*p));
    if (!p)
        return -ENOMEM;
    p->deadline_ms = p->grace_ms = UINT32_MAX;
    FILE *file = fopen(path, "r");
    if (!file) {
        int error = -errno;
        free(p);
        return error;
    }

    char line[MAX_LINE + 1];
    size_t number = 1, len = 0;
    int error = 0;
    for (;;) {
        int c = getc_unlocked(file);
        if (c == EOF && ferror(file)) {
            error = -EIO;
            break;
        }
        if (c == EOF || c == '\n') {
            line[len] = '\0';
            error = parse_line(p, line);
            if (error || c == EOF)
                break;
            len = 0;
            number++;
        } else if (!c || len == MAX_LINE) {
            error = !c ? -EINVAL : -E2BIG;
            break;
        } else {
            line[len++] = (char)c;
        }
    }
    if (fclose(file) && !error)
        error = -errno;
    if (!error && (!*p->table || !p->listener_count))
        error = -EINVAL;
    if (p->grace_ms == UINT32_MAX)
        p->grace_ms = 2000;
    if (p->deadline_ms == UINT32_MAX)
        p->deadline_ms = 50;
    // Even an early GET must cover the rest of the transaction and timer
    // rounding. In particular, never offer a permanent zero timeout.
    if (!error && p->grace_ms < p->deadline_ms + 20)
        error = -ERANGE;
    if (error) {
        fprintf(stderr, "smartdns nftables: %s:%zu: %s\n", path, number, strerror(-error));
        policy_free(p);
        return error;
    }

    for (size_t i = 0; i < p->listener_count; i++) {
        struct listener *l = &p->listeners[i];
        if (l->count > 1)
            qsort(l->rules, l->count, sizeof(*l->rules), compare_rules);
    }
    *out = p;
    return 0;
}
