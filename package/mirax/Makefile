#
# OpenWrt package: mirax - Xray VPN control with a LuCI front-end.
#
# Build with an OpenWrt SDK matching the target (24.10, aarch64_cortex-a53):
#   cp -r package/mirax <sdk>/package/mirax
#   make package/mirax/compile V=s
#
include $(TOPDIR)/rules.mk

PKG_NAME:=mirax
PKG_VERSION:=0.5.0
PKG_RELEASE:=1

PKG_MAINTAINER:=Mirax
PKG_LICENSE:=MIT

include $(INCLUDE_DIR)/package.mk

define Package/mirax
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=VPN
  TITLE:=Xray VPN control (subscription, routing, node switching)
  # Deliberately no xray-core dependency: the feed ships 25.1.30, which
  # cannot complete REALITY against current servers. mirax fetches a
  # current one itself: `mirax xray update`.
  DEPENDS:=+curl +ucode +ucode-mod-fs +ucode-mod-uci \
           +jsonfilter +nftables +kmod-nft-tproxy +kmod-nf-socket \
           +kmod-nft-queue +kmod-nfnetlink-queue \
           +luci-base +rpcd
  PKGARCH:=all
endef

define Package/mirax/description
  mirax manages an Xray instance driven by a provider subscription:
  it fetches the node list, rebuilds the Xray config, installs the
  nftables/policy-routing layer that steers LAN traffic into tproxy,
  and lets you switch nodes from LuCI.

  Only listed destinations go through the VPN. What stays direct can be
  helped past DPI by zapret2, which mirax downloads, runs and updates.
endef

define Package/mirax/conffiles
/etc/config/mirax
endef

# Everything ships as-is from root/.
define Build/Compile
endef

define Package/mirax/install
	$(CP) ./root/. $(1)/
	$(INSTALL_DIR) $(1)/etc/mirax/assets
endef

define Package/mirax/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0

/etc/init.d/rpcd restart >/dev/null 2>&1
rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null

echo "mirax installed. It runs Xray >= 26; get or update it with"
echo "  mirax xray update"
echo "Then import a subscription and turn it on, in LuCI under"
echo "Services -> Mirax or here:"
echo "  mirax sub import home 'https://...'"
echo "  mirax enable"
exit 0
endef

define Package/mirax/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0

# Stops the engine and gives LuCI its original listener back.
/etc/init.d/mirax stop >/dev/null 2>&1
/etc/init.d/mirax disable >/dev/null 2>&1
/etc/init.d/mirax-zapret stop >/dev/null 2>&1
/etc/init.d/mirax-zapret disable >/dev/null 2>&1
exit 0
endef

$(eval $(call BuildPackage,mirax))
