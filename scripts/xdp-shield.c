/*
 * NAMICHX OS Shield — eBPF / XDP Line-Rate DDoS Packet Filter
 * Drops malformed TCP scans, fragmented floods, and UDP amplification packets
 * directly in the NIC driver before Linux allocates sk_buff (millions of PPS).
 *
 * Compile: clang -O2 -target bpf -c scripts/xdp-shield.c -o xdp-shield.o
 * Attach:  sudo ip link set dev eth0 xdp obj xdp-shield.o sec xdp
 * Detach:  sudo ip link set dev eth0 xdp off
 */
#include <linux/bpf.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/tcp.h>
#include <linux/udp.h>
#include <linux/in.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_endian.h>

SEC("xdp")
int namichx_xdp_shield(struct xdp_md *ctx) {
    void *data_end = (void *)(long)ctx->data_end;
    void *data     = (void *)(long)ctx->data;

    struct ethhdr *eth = data;
    if ((void *)(eth + 1) > data_end)
        return XDP_PASS;

    if (eth->h_proto != bpf_htons(ETH_P_IP))
        return XDP_PASS;

    struct iphdr *ip = (void *)(eth + 1);
    if ((void *)(ip + 1) > data_end)
        return XDP_PASS;

    // 1. Drop IP fragments (commonly abused in volumetric UDP/ICMP floods)
    if (ip->frag_off & bpf_htons(0x1FFF))
        return XDP_DROP;

    // 2. Drop known UDP Amplification ports (Memcached 11211, SSDP 1900, Chargen 19, QOTD 17)
    if (ip->protocol == IPPROTO_UDP) {
        struct udphdr *udp = (void *)ip + (ip->ihl * 4);
        if ((void *)(udp + 1) > data_end)
            return XDP_PASS;
        __u16 dport = bpf_ntohs(udp->dest);
        if (dport == 11211 || dport == 1900 || dport == 19 || dport == 17)
            return XDP_DROP;
    }

    // 3. Drop malformed TCP scans (NULL, XMAS, SYN+FIN, SYN+RST)
    if (ip->protocol == IPPROTO_TCP) {
        struct tcphdr *tcp = (void *)ip + (ip->ihl * 4);
        if ((void *)(tcp + 1) > data_end)
            return XDP_PASS;

        __u8 flags = ((__u8 *)tcp)[13];
        if (flags == 0) return XDP_DROP;                              // NULL scan
        if ((flags & 0x03) == 0x03) return XDP_DROP;                  // SYN + FIN
        if ((flags & 0x06) == 0x06) return XDP_DROP;                  // SYN + RST
        if ((flags & 0x29) == 0x29) return XDP_DROP;                  // XMAS (FIN+PSH+URG)
    }

    return XDP_PASS;
}

char _license[] SEC("license") = "GPL";
