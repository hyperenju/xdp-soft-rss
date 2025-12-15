#!/usr/bin/env bash
set -euo pipefail

NS_RX="${NS_RX:-ns_rx}"
NS_TX="${NS_TX:-ns_tx}"
DEV="${DEV:-veth0}"

RX_IPV6="${RX_IPV6:-2001:db8:1::1}"
TX_IPV6="${TX_IPV6:-2001:db8:2::1}"
RX_IPV4="${RX_IPV4:-192.0.2.1}"
TX_IPV4="${TX_IPV4:-192.0.3.1}"

usage() {
	cat <<EOF
Usage:
  $0 setup        # default
  $0 cleanup
  $0 status

Env vars:
  NS_RX, NS_TX, DEV
  RX_IPV6, TX_IPV6, RX_IPV4, TX_IPV4
EOF
}

netns_exists() {
	ip netns list | awk '{print $1}' | grep -qx "$1"
}

cleanup() {
	if netns_exists "$NS_RX"; then
		ip netns del "$NS_RX"
	fi
	if netns_exists "$NS_TX"; then
		ip netns del "$NS_TX"
	fi
}

setup_one_side() {
	local ns="$1"
	local local_ipv6="$2"
	local remote_ipv6="$3"
	local local_ipv4="$4"
	local remote_ipv6_prefix="$5"

	ip -n "$ns" link set lo up
	ip -n "$ns" link set "$DEV" up
	ip -n "$ns" -6 addr add "${local_ipv6}/64" dev "$DEV"
	ip -n "$ns" -6 route add "$remote_ipv6_prefix" dev "$DEV"

	ip -n "$ns" tunnel add ipip6-tun mode ipip6 local "$local_ipv6" remote "$remote_ipv6" dev "$DEV"
	ip -n "$ns" link set ipip6-tun up

	ip -n "$ns" route add 0.0.0.0/0 dev ipip6-tun
	ip -n "$ns" addr add "$local_ipv4" dev "$DEV"

	if command -v ethtool >/dev/null 2>&1; then
		ip netns exec "$ns" ethtool -K "$DEV" tx off || true
	fi
}

setup() {
	cleanup

	ip netns add "$NS_RX"
	ip netns add "$NS_TX"

	ip link add "$DEV" netns "$NS_RX" type veth peer name "$DEV" netns "$NS_TX"

	setup_one_side "$NS_RX" "$RX_IPV6" "$TX_IPV6" "$RX_IPV4" "2001:db8:2::/64"
	setup_one_side "$NS_TX" "$TX_IPV6" "$RX_IPV6" "$TX_IPV4" "2001:db8:1::/64"
}

status() {
	echo "namespaces:"
	ip netns list | grep -E "^(${NS_RX}|${NS_TX})\\b" || true
	echo

	for ns in "$NS_RX" "$NS_TX"; do
		if ! netns_exists "$ns"; then
			continue
		fi
		echo "[$ns] links/addr/routes:"
		ip -n "$ns" -br link || true
		ip -n "$ns" -br addr || true
		ip -n "$ns" -6 route || true
		ip -n "$ns" route || true
		echo
	done
}

cmd="${1:-setup}"
case "$cmd" in
	setup) setup ;;
	cleanup) cleanup ;;
	status) status ;;
	-h|--help|help) usage ;;
	*) usage; exit 2 ;;
esac
