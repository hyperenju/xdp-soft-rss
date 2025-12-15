#!/usr/bin/env bash
set -euo pipefail

NS_RX="${NS_RX:-ns_rx}"
NS_TX="${NS_TX:-ns_tx}"

RX_IPV6="${RX_IPV6:-2001:db8:1::1}"
TX_IPV6="${TX_IPV6:-2001:db8:2::1}"
RX_IPV4="${RX_IPV4:-192.0.2.1}"
TX_IPV4="${TX_IPV4:-192.0.3.1}"

usage() {
	cat <<EOF
Usage:
  $0 setup [rxdev txdev]
  $0 cleanup [rxdev txdev]
  $0 status [rxdev txdev]

Env vars:
  RX_DEV, TX_DEV
  NS_RX, NS_TX
  RX_IPV6, TX_IPV6, RX_IPV4, TX_IPV4
EOF
}

require_devs() {
	if [ "${RX_DEV:-}" = "" ] || [ "${TX_DEV:-}" = "" ]; then
		echo "rxdev/txdev are required" >&2
		usage >&2
		exit 2
	fi
	if [ "$RX_DEV" = "$TX_DEV" ]; then
		echo "rxdev and txdev must be different" >&2
		exit 2
	fi
}

netns_exists() {
	ip netns list | awk '{print $1}' | grep -qx "$1"
}

dev_in_ns() {
	local ns="$1"
	local dev="$2"
	ip -n "$ns" link show dev "$dev" >/dev/null 2>&1
}

move_to_root_if_present() {
	local ns="$1"
	local dev="$2"
	if netns_exists "$ns" && dev_in_ns "$ns" "$dev"; then
		ip -n "$ns" link set "$dev" netns 1
	fi
}

cleanup() {
	require_devs

	move_to_root_if_present "$NS_RX" "$RX_DEV"
	move_to_root_if_present "$NS_TX" "$TX_DEV"

	if netns_exists "$NS_RX"; then
		ip netns del "$NS_RX"
	fi
	if netns_exists "$NS_TX"; then
		ip netns del "$NS_TX"
	fi
}

setup_one_side() {
	local ns="$1"
	local dev="$2"
	local local_ipv6="$3"
	local remote_ipv6="$4"
	local local_ipv4="$5"
	local remote_ipv6_prefix="$6"

	ip -n "$ns" link set lo up
	ip -n "$ns" link set "$dev" up
	ip -n "$ns" -6 addr add "${local_ipv6}/64" dev "$dev"
	ip -n "$ns" -6 route add "$remote_ipv6_prefix" dev "$dev"

	ip -n "$ns" tunnel add ipip6-tun mode ipip6 local "$local_ipv6" remote "$remote_ipv6" dev "$dev"
	ip -n "$ns" link set ipip6-tun up

	ip -n "$ns" route add 0.0.0.0/0 dev ipip6-tun
	ip -n "$ns" addr add "$local_ipv4" dev "$dev"
}

setup_i40e_rx_flow_hash() {
	if ! command -v ethtool >/dev/null 2>&1; then
		echo "ethtool is required" >&2
		exit 2
	fi

	# Emulate a NIC which doesn't hash on inner headers by restricting hashing
	# to IP addresses only (no L4 ports).
	ip netns exec "$NS_RX" ethtool -N "$RX_DEV" rx-flow-hash udp4 sd
	ip netns exec "$NS_RX" ethtool -N "$RX_DEV" rx-flow-hash tcp4 sd
}

setup() {
	require_devs
	cleanup

	ip netns add "$NS_RX"
	ip netns add "$NS_TX"

	ip link set "$RX_DEV" netns "$NS_RX"
	ip link set "$TX_DEV" netns "$NS_TX"

	setup_one_side "$NS_RX" "$RX_DEV" "$RX_IPV6" "$TX_IPV6" "$RX_IPV4" "2001:db8:2::/64"
	setup_one_side "$NS_TX" "$TX_DEV" "$TX_IPV6" "$RX_IPV6" "$TX_IPV4" "2001:db8:1::/64"

	setup_i40e_rx_flow_hash
}

status() {
	require_devs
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
shift || true

RX_DEV="${RX_DEV:-}"
TX_DEV="${TX_DEV:-}"
if [ "$#" -ge 2 ]; then
	RX_DEV="$1"
	TX_DEV="$2"
fi

case "$cmd" in
	setup) setup ;;
	cleanup) cleanup ;;
	status) status ;;
	-h|--help|help) usage ;;
	*) usage; exit 2 ;;
esac
