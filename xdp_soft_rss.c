//go:build ignore

#include <linux/bpf.h>
#include <bpf/bpf_endian.h>
#include <bpf/bpf_helpers.h>
#include <linux/icmp.h>
#include <linux/if_ether.h>
#include <linux/in.h>
#include <linux/ip.h>
#include <linux/ipv6.h>
#include <linux/tcp.h>
#include <linux/udp.h>

#ifndef MAX_SOFT_RSS_CPUS
#define MAX_SOFT_RSS_CPUS 4
#endif

struct {
    __uint(type, BPF_MAP_TYPE_CPUMAP);
    __type(key, __u32);
    __type(value, struct bpf_cpumap_val);
    __uint(max_entries, MAX_SOFT_RSS_CPUS);
} cpu_map SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_PERCPU_ARRAY); // zero-initialized
    __type(key, __u32);
    __type(value, __u64);
    __uint(max_entries, 1);
} remote_cpu SEC(".maps");

// RSS Toeplitz hash for IPv4 4-tuple. Uses the standard 40-byte key.
static __always_inline __u32 hash_toeplitz(__be32 saddr, __be32 daddr,
                                           __be16 sport, __be16 dport) {
    static const __u8 rss_key[40] = {
        0x11, 0x16, 0x15, 0x74, 0x8d, 0x89, 0x15, 0x61, 0xf2, 0x71,
        0xe1, 0x13, 0xf0, 0xde, 0x0b, 0x92, 0xf6, 0x2d, 0x05, 0x70,
        0xa9, 0xe2, 0x9a, 0x61, 0x1d, 0x9e, 0x61, 0x0a, 0x7d, 0xed,
        0x52, 0xfb, 0x03, 0x64, 0xd8, 0x60, 0x29, 0x6c, 0xd7, 0x7b};

    struct {
        __be32 saddr;
        __be32 daddr;
        __be16 sport;
        __be16 dport;
    } tuple = {
        .saddr = saddr,
        .daddr = daddr,
        .sport = sport,
        .dport = dport,
    };

    const __u8 *data = (const __u8 *)&tuple;
    __u32 hash = 0;
    int key_bit = 0;

    for (int byte = 0; byte < sizeof(tuple); byte++) {
        __u8 b = data[byte];
        for (int bit = 0; bit < 8; bit++, key_bit++) {
            if (b & (1 << (7 - bit))) {
                int kb = key_bit >> 3;
                int shift = 8 - (key_bit & 7);
                // Need 32 bits starting at key_bit; 5 bytes cover up to
                // shift=1.
                __u64 kc = ((__u64)rss_key[kb] << 32) |
                           ((__u64)rss_key[kb + 1] << 24) |
                           ((__u64)rss_key[kb + 2] << 16) |
                           ((__u64)rss_key[kb + 3] << 8) |
                           (__u64)rss_key[kb + 4];
                hash ^= (__u32)(kc >> shift);
            }
        }
    }

    return hash;
}

static __always_inline __u32 hash_icmp(__be32 saddr, __be32 daddr,
                                       struct icmphdr *icmp) {
    // Align ICMP hashing with Toeplitz 4-tuple: echo系は id/seq、その他は
    // type/code を疑似ポートとして使う。
    __be16 ps = 0;
    __be16 pd = 0;

    if (icmp->type == ICMP_ECHO || icmp->type == ICMP_ECHOREPLY) {
        ps = icmp->un.echo.id;
        pd = icmp->un.echo.sequence;
    } else {
        __u16 tc = ((__u16)icmp->type << 8) | icmp->code;
        ps = bpf_htons(tc);
    }

    return hash_toeplitz(saddr, daddr, ps, pd);
}

#define IPV6_EXTENSION_HEADER_WALK_LIMIT 8

static struct iphdr *parse_ipip6(struct ipv6hdr *ip6, void *data_end) {
    void *cursor = ip6 + 1;
    struct iphdr *ip;
    __u8 nexthdr;

    if (cursor > data_end)
        return NULL;

    nexthdr = ip6->nexthdr;

    for (int i = 0; i < IPV6_EXTENSION_HEADER_WALK_LIMIT; i++) {
        if (nexthdr == IPPROTO_DSTOPTS || nexthdr == IPPROTO_HOPOPTS ||
            nexthdr == IPPROTO_ROUTING) {
            struct ipv6_opt_hdr *oh;
            if (cursor + sizeof(*oh) > data_end)
                return NULL;

            oh = cursor;
            nexthdr = oh->nexthdr;
            cursor += (oh->hdrlen + 1) * 8;
        } else if (nexthdr == IPPROTO_NONE || nexthdr == IPPROTO_FRAGMENT) {
            return NULL;
        } else {
            break;
        }
    }

    if (nexthdr != IPPROTO_IPIP)
        return NULL;

    ip = cursor;
    if ((void *)(ip + 1) > data_end)
        return NULL;

    if ((void *)ip + ip->ihl * 4 > data_end)
        return NULL;

    return ip;
}

static __always_inline __s32 calc_cpu(struct iphdr *ip, void *data_end) {
    struct icmphdr *icmp;
    struct udphdr *udp;
    struct tcphdr *tcp;

    switch (ip->protocol) {
    case IPPROTO_UDP:
        udp = (void *)ip + ip->ihl * 4;
        if ((void *)(udp + 1) > data_end)
            return -1;

        return hash_toeplitz(ip->saddr, ip->daddr, udp->source, udp->dest) %
              MAX_SOFT_RSS_CPUS;

    case IPPROTO_TCP:
        tcp = (void *)ip + ip->ihl * 4;
        if ((void *)(tcp + 1) > data_end)
            return -1;

        return hash_toeplitz(ip->saddr, ip->daddr, tcp->source, tcp->dest) %
              MAX_SOFT_RSS_CPUS;

    case IPPROTO_ICMP:
        icmp = (void *)ip + ip->ihl * 4;
        if ((void *)(icmp + 1) > data_end)
            return -1;

        return hash_icmp(ip->saddr, ip->daddr, icmp) % MAX_SOFT_RSS_CPUS;

    default:
        return -1;
    }
}

SEC("xdp_ipip6_rss")
int xdp_prog(struct xdp_md *ctx) {
    void *data_end = (void *)(long)ctx->data_end;
    void *data = (void *)(long)ctx->data;
    struct ethhdr *eth = data;
    struct ipv6hdr *ip6;
    struct iphdr *ip;
    __s32 cpu;

    if ((void *)(eth + 1) > data_end)
        return XDP_PASS;

    if (eth->h_proto != bpf_htons(ETH_P_IPV6))
        return XDP_PASS;

    ip = parse_ipip6((struct ipv6hdr *)(eth + 1), data_end);
    if (!ip)
        return XDP_PASS;

    cpu = calc_cpu(ip, data_end);
    if (cpu < 0)
        return XDP_PASS;

    return bpf_redirect_map(&cpu_map, cpu, 0);
}

SEC("xdp/cpumap")
int xdp_on_cpu(struct xdp_md *ctx) {
    __u32 cpu = bpf_get_smp_processor_id();
    __u64 *value = bpf_map_lookup_percpu_elem(&remote_cpu, &(__u32){0}, cpu);
    if (value) {
        __sync_fetch_and_add(value, 1);
    }

    return XDP_PASS;
}

char _license[] SEC("license") = "GPL";
