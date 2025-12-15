# i40e (physical NIC) demo

This example uses two physical NIC ports (e.g. Intel i40e) to demonstrate the
soft RSS behavior on NICs which cannot compute RSS hashes from inner headers.

It creates two namespaces (`ns_rx` and `ns_tx`), moves one NIC into each, and
builds an IPIP6 tunnel to generate `UDP over IPv4 over IPv6` traffic.

## Requirements

- Two NIC ports cabled together (or on the same L2 segment)
- `ip` (iproute2)
- `ethtool` (required)
- `iperf` (iperf2)

## Why change `rx-flow-hash`?

On i40e we intentionally configure the NIC's RSS hash for `udp4`/`tcp4` to use
only `sd` (IPv4 src/dst addresses), excluding L4 ports. This emulates a NIC
which cannot hash on inner headers, so the distribution across CPUs comes from
this project's XDP inner-header hashing instead.

## Setup / cleanup

Pick the two devices (example):

```sh
ip link show enp5s0f0np0
ip link show enp5s0f1np1
```

Export them for convenience:

```sh
export RX_DEV=enp5s0f0np0
export TX_DEV=enp5s0f1np1
```

Setup:

```sh
sudo ./examples/i40e/setup.sh setup
sudo ./examples/i40e/setup.sh status
```

Cleanup:

```sh
sudo ./examples/i40e/setup.sh cleanup
```

## Attach XDP and run iperf2

Build + attach to the RX device inside `ns_rx`:

```sh
SOFT_RSS_BPF_CFLAGS="-DMAX_SOFT_RSS_CPUS=$(nproc)" go generate ./... && go build
sudo ip netns exec ns_rx ./xdp_soft_rss "$RX_DEV"
```

Run `iperf` server in `ns_rx`:

```sh
sudo ip netns exec ns_rx iperf -us
```

Send UDP traffic from `ns_tx` to the inner IPv4 address. `-P 4` uses 4
sockets, making it easy to generate different inner 4-tuples:

```sh
sudo ip netns exec ns_tx iperf -uc 192.0.2.1 -P 4 -l 0
```

You can also scale `-P` up to the number of available CPUs, for example:

```sh
sudo ip netns exec ns_tx iperf -uc 192.0.2.1 -P "$(nproc)" -l 0
```

## What to look at

- The per-CPU bar chart should show distribution across CPUs when traffic flows.
- Compare `xdp_soft_rss` off/on for NIC dropped/missed metrics.

Example (i40e, `-P 4`):

```sh
sudo ip netns exec ns_rx ethtool -S "$RX_DEV" | grep missed
```

- Without `xdp_soft_rss`: `rx_missed_errors: 10065176`
- With `xdp_soft_rss` (distributed across 4 CPUs): `rx_missed_errors: 23294` (~0.3%)

Note: `ethtool -S` counter names are driver-dependent. Some similar counters may
also be visible via `ip -s link show`, for example:

```sh
sudo ip netns exec ns_rx ip -s link show "$RX_DEV"
```
