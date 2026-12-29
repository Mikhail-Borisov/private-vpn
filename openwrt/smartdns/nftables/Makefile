# Build against the exact headers produced by ../prepare.sh.
OUT ?= build
CFLAGS ?= -O2
WARN = -std=gnu11 -Wall -Wextra -Werror -pthread
COMPILE = $(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) -I. $(LDFLAGS)
SRC = plugin.c policy.c wire.c writer.c nft.c
HEADERS = policy.h wire.h writer.h nft.h

.PHONY: all tests
all: $(OUT)/sdp.so
tests: $(OUT)/policy-test $(OUT)/wire-test $(OUT)/writer-test $(OUT)/kernel-test

$(OUT):
	mkdir -p "$@"

$(OUT)/sdp.so: $(SRC) $(HEADERS) exports.map $(SMARTDNS_INCLUDE)/smartdns/dns_plugin.h $(SMARTDNS_INCLUDE)/smartdns/dns_server.h | $(OUT)
	$(COMPILE) -I"$(SMARTDNS_INCLUDE)" -fPIC -shared -Wl,--version-script=exports.map $(SRC) -o "$@"

$(OUT)/%-test: ../tests/%_test.c %.c $(HEADERS) | $(OUT)
	$(COMPILE) "$<" "$*.c" -o "$@"

$(OUT)/kernel-test: ../tests/kernel_test.c nft.c policy.c $(HEADERS) | $(OUT)
	$(COMPILE) -Wl,--wrap=recvfrom "$<" nft.c policy.c -o "$@"
