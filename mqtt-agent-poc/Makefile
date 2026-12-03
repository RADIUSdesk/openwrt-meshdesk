# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later

include $(TOPDIR)/rules.mk

PKG_NAME:=mdpoc
PKG_VERSION:=0.2.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-3.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/mdpoc
  SECTION:=net
  CATEGORY:=Network
  TITLE:=MQTT management agent (proof of concept)
  DEPENDS:=+lua +lua-mosquitto +lua-cjson +libuci-lua
  PKGARCH:=all
endef

define Package/mdpoc/description
 Standalone proof of concept: an agent that receives its config over MQTT,
 applies it with automatic rollback, and reports status and stats.
endef

define Package/mdpoc/conffiles
/etc/config/mdpoc
/etc/mdpoc/
endef

define Build/Compile
endef

define Package/mdpoc/install
	$(INSTALL_DIR) $(1)/usr/sbin $(1)/usr/lib/mdpoc $(1)/etc/init.d $(1)/etc/config
	$(INSTALL_BIN) ./files/usr/sbin/mdpoc-agent $(1)/usr/sbin/
	$(INSTALL_DATA) ./files/usr/lib/mdpoc/*.lua $(1)/usr/lib/mdpoc/
	$(INSTALL_BIN) ./files/usr/lib/mdpoc/apply-example.sh $(1)/usr/lib/mdpoc/
	$(INSTALL_BIN) ./files/etc/init.d/mdpoc $(1)/etc/init.d/
	$(INSTALL_CONF) ./files/etc/config/mdpoc $(1)/etc/config/
endef

$(eval $(call BuildPackage,mdpoc))
