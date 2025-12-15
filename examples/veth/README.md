# veth + IPIP6 demo

This example sets up two network namespaces connected by a veth pair (`veth0` in
both namespaces). It then configures an IPIP6 tunnel so you can generate
IPv6(IPIP)->IPv4 UDP traffic and observe the soft RSS behavior.

## Requirements

- `ip` (iproute2)
- `iperf` (iperf2)
- `ethtool` (required)
  - veth has TX checksum offload enabled by default, and the checksum may not be
    computed when packets are handed directly to the peer veth.
  - The RX side can drop such packets, so this demo disables TX offload.

## Setup / cleanup

```sh
sudo ./examples/veth/setup.sh setup
sudo ./examples/veth/setup.sh status
sudo ./examples/veth/setup.sh cleanup
```

Defaults:
- RX namespace: `ns_rx` (`veth0`, `2001:db8:1::1`, `192.0.2.1`)
- TX namespace: `ns_tx` (`veth0`, `2001:db8:2::1`, `192.0.3.1`)

## Attach XDP

Attach on the RX side (XDP runs on ingress):

```sh
SOFT_RSS_BPF_CFLAGS="-DMAX_SOFT_RSS_CPUS=$(nproc)" go generate ./... && go build
sudo ip netns exec ns_rx ./xdp_soft_rss veth0
```

## Generate traffic

Start a UDP sink in `ns_rx`:

```sh
sudo ip netns exec ns_rx iperf -us
```

Send UDP packets from `ns_tx` to the inner IPv4 address (`UDP over IPv4 over IPv6`).
`-P 4` uses 4 sockets, making it easy to generate different inner 4-tuples:

```sh
sudo ip netns exec ns_tx iperf -uc 192.0.2.1 -P 4 -l 0
```

You can also scale `-P` up to the number of available CPUs to increase the
number of distinct 4-tuples (and potential CPU fanout), for example:

```sh
sudo ip netns exec ns_tx iperf -uc 192.0.2.1 -P "$(nproc)" -l 0
```
