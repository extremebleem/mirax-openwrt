#!/usr/bin/env bash
# Push the mirax file tree to the router without building an ipk.
#
#   ./scripts/deploy.sh          install/update files (mirax stays disabled)
#   ./scripts/deploy.sh remove   take the files back off the router
set -euo pipefail

cd "$(dirname "$0")/.."
set -a; . ./.env; set +a

ROOT='package/mirax/root'
RSH='./scripts/rsh'

case "${1:-install}" in

install)
	echo "==> packing $ROOT"
	tar -C "$ROOT" -czf /tmp/mirax-deploy.tar.gz .

	echo "==> uploading"
	./scripts/rcp /tmp/mirax-deploy.tar.gz ":$MIRAX_REMOTE_TMP.tar.gz"

	echo "==> installing"
	$RSH "
		set -e
		mkdir -p /etc/mirax /tmp/mirax

		# busybox tar has no --exclude, so keep the user's settings by hand.
		keep=''
		if [ -f /etc/config/mirax ]; then
			cp /etc/config/mirax /tmp/mirax/config.keep
			keep=1
		fi

		tar -xzf $MIRAX_REMOTE_TMP.tar.gz -C /
		rm -f $MIRAX_REMOTE_TMP.tar.gz

		if [ -n \"\$keep\" ]; then
			mv /tmp/mirax/config.keep /etc/config/mirax
			echo '    kept existing /etc/config/mirax'
		else
			echo '    installed default /etc/config/mirax'
		fi

		# Gone from the package; it could steer the LAN into a dead engine.
		rm -f /etc/hotplug.d/firewall/99-mirax

		chmod +x /usr/bin/mirax /usr/lib/mirax/*.sh /usr/share/mirax/*.uc \
		         /usr/libexec/rpcd/luci.mirax /etc/init.d/mirax \
		         /etc/init.d/mirax-zapret /etc/hotplug.d/iface/9*-mirax*

		/etc/init.d/rpcd restart >/dev/null 2>&1
		rm -f /tmp/luci-indexcache* 2>/dev/null
		rm -rf /tmp/luci-modulecache 2>/dev/null

		/etc/init.d/mirax enable >/dev/null 2>&1 || true
		# The watchdog is the service; without it nothing revives the engine.
		# Starting it again also clears a manual \`mirax stop\`.
		/etc/init.d/mirax restart >/dev/null 2>&1 || true
		# Only once it was turned on: \`mirax zapret enable\` or \`import\`.
		! /etc/init.d/mirax-zapret enabled || /usr/bin/mirax zapret apply >/dev/null 2>&1 || true
		echo '    done'
	"

	echo
	$RSH 'mirax status' || true
	echo
	echo "Installed. mirax does not touch traffic until it is enabled:"
	echo "  ./scripts/rsh 'mirax enable'"
	;;

remove)
	echo "==> removing mirax from the router"
	$RSH '
		/etc/init.d/mirax stop >/dev/null 2>&1 || true
		/etc/init.d/mirax disable >/dev/null 2>&1 || true
		/etc/init.d/mirax-zapret stop >/dev/null 2>&1 || true
		/etc/init.d/mirax-zapret disable >/dev/null 2>&1 || true
		rm -f  /usr/bin/mirax /etc/init.d/mirax /etc/init.d/mirax-zapret \
		       /etc/hotplug.d/iface/95-mirax /etc/hotplug.d/iface/96-mirax-zapret /usr/share/ucode/mirax.uc /usr/libexec/rpcd/luci.mirax \
		       /usr/share/rpcd/acl.d/luci-app-mirax.json \
		       /usr/share/luci/menu.d/luci-app-mirax.json
		rm -rf /usr/lib/mirax /usr/lib/mirax-zapret /usr/share/mirax /www/luci-static/resources/view/mirax \
		       /www/luci-static/resources/mirax
		/etc/init.d/rpcd restart >/dev/null 2>&1
		rm -f /tmp/luci-indexcache* 2>/dev/null
		echo "    removed (kept /etc/config/mirax and /etc/mirax)"
	'
	;;

*)
	echo "usage: $0 [install|remove]" >&2
	exit 1
	;;
esac
