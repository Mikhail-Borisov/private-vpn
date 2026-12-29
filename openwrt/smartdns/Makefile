include $(TOPDIR)/rules.mk
include $(CURDIR)/upstream.conf

PKG_NAME:=smartdns-hook
PKG_VERSION:=$(SMARTDNS_VERSION)
PKG_RELEASE:=1
PKG_SOURCE:=smartdns-Release$(PKG_VERSION).tar.gz
PKG_SOURCE_URL:=https://codeload.github.com/smartdns/smartdns/tar.gz/refs/tags/Release$(PKG_VERSION)?
PKG_HASH:=$(SMARTDNS_SHA256)
PKG_LICENSE:=GPL-3.0-or-later
PKG_LICENSE_FILES:=source/LICENSE
PKG_BUILD_PARALLEL:=1

include $(INCLUDE_DIR)/package.mk

define Package/smartdns-hook
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=IP Addresses and Names
  TITLE:=SmartDNS with a required pre-send reply hook
  URL:=https://github.com/smartdns/smartdns
  DEPENDS:=+libgcc +libpthread +libopenssl +libatomic +zlib
endef

define Package/smartdns-hook/description
  A separate SmartDNS executable requiring one v1 reply provider.
  No init service or UCI configuration is installed.
endef

define Package/smartdns-hook-nftables
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=IP Addresses and Names
  TITLE:=Timed nftables sets for SmartDNS replies
  DEPENDS:=+smartdns-hook +libgcc +libpthread +libatomic
  # Use the target's nftables kernel module. The provider builds against UAPI headers.
  EXTRA_DEPENDS:=smartdns-hook (=$(PKG_VERSION)-r$(PKG_RELEASE)), kmod-nft-core (>=6.12)
endef

define Package/smartdns-hook-nftables/description
  Per-listener DNS reply provider for pre-created timed inet sets.
  The provider and host must be upgraded together.
endef

# Use the same checked source and patch path as the host regression suite.
# Only this package build changes upstream's filesystem defaults.
define Build/Prepare
	bash "$(CURDIR)/prepare.sh" "$(PKG_BUILD_DIR)/source" "$(DL_DIR)/$(PKG_SOURCE)"
	$(SED) '/^#define SMARTDNS_.* "\//s|/smartdns|/smartdns-hook|' \
		$(PKG_BUILD_DIR)/source/src/include/smartdns/dns_conf.h \
		$(PKG_BUILD_DIR)/source/src/smartdns.c
	$(SED) 's|/smartdns"|/smartdns-hook"|g' $(PKG_BUILD_DIR)/source/src/dns_conf/plugin.c
	$(INSTALL_DIR) $(PKG_BUILD_DIR)/nftables
	$(CP) $(CURDIR)/nftables/Makefile $(CURDIR)/nftables/exports.map \
		$(CURDIR)/nftables/*.c $(CURDIR)/nftables/*.h $(PKG_BUILD_DIR)/nftables/
endef

MAKE_PATH:=source/src

define Build/Compile
	$(call Build/Compile/Default,VER="$(PKG_VERSION)-hook" NO_GIT_VER=1 WITH_ZLIB=1)
	+$(MAKE_VARS) $(MAKE) $(PKG_JOBS) -C $(PKG_BUILD_DIR)/nftables \
		$(MAKE_FLAGS) SMARTDNS_INCLUDE="$(PKG_BUILD_DIR)/source/src/include" all
endef

define Package/smartdns-hook/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/source/src/smartdns $(1)/usr/sbin/smartdns-hook
endef

define Package/smartdns-hook-nftables/install
	$(INSTALL_DIR) $(1)/usr/lib/smartdns-hook
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/nftables/build/sdp.so $(1)/usr/lib/smartdns-hook/sdp.so
endef

$(eval $(call BuildPackage,smartdns-hook))
$(eval $(call BuildPackage,smartdns-hook-nftables))
