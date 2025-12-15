# Quick start
Prerequisites:
- Environment where `IPv4 over IPv6` (IPIP6) traffic is present / configured.
- A NIC/driver that supports native XDP (generic mode is not tested).
See [examples/](examples/) for detailed setups.

```
$ go generate ./... && go build && sudo ./xdp_soft_rss <ifname>
```

# Goal

Some NICs either (1) only perform RSS based on the *outer* header for
encapsulated packets, or (2) do not support RSS. In such cases, receive queues
and CPU utilization can become skewed.

This repository demonstrates an eBPF-based "soft RSS" pipeline using
`BPF_MAP_TYPE_CPUMAP` to steer packets across CPUs *before* an skb is built, so
performance can scale with CPU even when hardware RSS is insufficient.

Target scenario: `IPv4 over IPv6` (IPIP6). This encapsulation is common in
Japanese IPv4 Internet connectivity. When a NIC hashes only on the outer header
and ignores the inner header, inner-flow diversity does not translate into RSS
fanout and imbalance is expected.

Background:
- RSS with eBPF + CPUMAP (Red Hat): https://developers.redhat.com/blog/2021/05/13/receive-side-scaling-rss-with-ebpf-and-cpumap

# Requirements for `go generate`

`go generate` (BPF compilation via `bpf2go`) requires:
- `clang` (LLVM) in `PATH`
- Linux kernel UAPI headers (e.g. `<linux/bpf.h>`)
- libbpf headers (e.g. `<bpf/bpf_helpers.h>`)
- libc development headers (e.g. glibc headers like `gnu/stubs*.h`)

`ccache` is optional; if present, [scripts/gen-bpf.sh](scripts/gen-bpf.sh) uses repo-local cache dirs.

# Requirements for XDP attach

The NIC/driver must support XDP (see https://docs.ebpf.io/linux/program-type/BPF_PROG_TYPE_XDP/#driver-support).
This project assumes native XDP; generic mode is not tested. Note: `veth`
supports native XDP and is used in [examples/veth](examples/veth/README.md).

# Processing flow
```mermaid
flowchart LR
    ingress["IPv6 IPIP packet @ NIC"]
    xdp["XDP soft RSS (xdp_prog)"]
    hash["Toeplitz hash inner IPv4 4-tuple / ICMP; cpu = hash mod MAX_SOFT_RSS_CPUS"]
    cmap["cpumap (cpu_map)"]
    tramp["xdp_on_cpu on target CPU"]
    counter["remote_cpu[0] per-CPU counters"]
    user["userspace main: program cpumap entries with XdpOnCpu FD; render deltas"]

    ingress --> xdp
    xdp --> hash
    hash --> cmap
    cmap -- bpf_redirect_map --> tramp
    tramp --> counter
    user -- attach_trampolines --> cmap
    user -- lookup --> counter
```
- Based on XDP soft RSS + `BPF_MAP_TYPE_CPUMAP` (see the linked Red Hat article and kernel docs).
- Hash width and CPU fanout come from `MAX_SOFT_RSS_CPUS` (`SOFT_RSS_BPF_CFLAGS`, e.g. `-DMAX_SOFT_RSS_CPUS=8`).
- Userspace keeps the ASCII dashboard in sync by sizing itself from `cpu_map` MaxEntries.
- Some packets that are hard to parse safely in XDP are passed through with `XDP_PASS`.

# Sample output
```sh
$ SOFT_RSS_BPF_CFLAGS="-DMAX_SOFT_RSS_CPUS=8" go generate && go build && sudo ./xdp_soft_rss $DEV
```

```
[00:59:35] interval 1.0s
units: pkts (delta/total) | total delta 1.4M | total 27.7M
CPU 00:   346.1k     3.3M | ####################################################################
CPU 01:   350.3k     4.4M | #####################################################################
CPU 02:        0     4.4M |
CPU 03:        0     2.6M |
CPU 04:        0     2.7M |
CPU 05:   363.6k     3.6M | ########################################################################
CPU 06:        0     4.2M |
CPU 07:   348.9k     2.5M | #####################################################################
```

# Custom build-time flags
- Pass extra BPF `-D` flags via `SOFT_RSS_BPF_CFLAGS` when running `go generate`.
- Example: `SOFT_RSS_BPF_CFLAGS="-DMAX_SOFT_RSS_CPUS=8" go generate ./...`
- `go build` will then use the regenerated object, and the Go binary reads
  `CpuMap`'s `MaxEntries` so counters and rendering match the BPF constant.
- `go generate` runs [scripts/gen-bpf.sh](scripts/gen-bpf.sh) under the package directory; you can
  invoke the script directly if needed.

# Local veth lab
- [examples/veth/setup.sh](examples/veth/setup.sh) sets up `ns_rx` (RX) and `ns_tx` (TX) and configures an
  IPIP6 tunnel over `veth0`.
- See [examples/veth/README.md](examples/veth/README.md) for the full demo (attach XDP + generate UDP).

# i40e (physical NIC) lab
- See [examples/i40e/README.md](examples/i40e/README.md) for a two-port physical NIC setup that also
  forces `rx-flow-hash` to `sd` for `udp4`/`tcp4` (to emulate lack of inner-hash).

# What to look at

- The per-CPU bar chart should show distribution across CPUs when traffic flows.
- Compare `xdp_soft_rss` off/on for CPU utilization skew and NIC dropped/missed metrics.

Example (i40e, `iperf -uc 192.0.2.1 -P 4 -l 0`):
- Without `xdp_soft_rss`: `rx_missed_errors: 10065176`
- With `xdp_soft_rss` (distributed across 4 CPUs): `rx_missed_errors: 23294` (~0.3%)

Note: `ethtool -S` counter names are driver-dependent, so you may not have
`rx_missed_errors` on your NIC. Some similar counters may also be visible via
`ip -s link show <ifname>` (or inside a netns: `ip netns exec <ns> ip -s link show <ifname>`).
