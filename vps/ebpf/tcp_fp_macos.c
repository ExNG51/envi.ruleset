// SPDX-License-Identifier: GPL-2.0
/*
 * tcp_fp_macos.c - eBPF tc egress TCP SYN 指纹对齐（Linux -> macOS XNU）
 *
 * 设计要点：
 * 1. 自包含 Linux UAPI 结构体与 helper ID，无需 Linux 内核头文件与 CO-RE/BTF 依赖，
 *    可在 macOS Homebrew LLVM 或任意 Linux clang 上编译出小端通用 BPF 字节码。
 * 2. 零 BPF Map、零常驻用户态进程；提供 tc_eth（以太网）与 tc_l3（纯三层网卡）双入口。
 * 3. 仅处理本机发出的公网双栈（IPv4/IPv6）纯 SYN && !ACK 首包，所有非标准包与异常分支
 *    一律原样返回 TC_ACT_UNSPEC，绝不丢包。
 * 4. 仅重排 TCP Options 并扩尾 4 字节（20B -> 24B），保留内核原生协商出的 MSS / WScale / TSval；
 *    Window Scale 数值由前置 sysctl 对齐，避免破坏连接状态。
 */

typedef unsigned char __u8;
typedef unsigned short __u16;
typedef unsigned int __u32;
typedef unsigned long long __u64;
typedef signed long long __s64;
typedef __u16 __be16;
typedef __u32 __be32;
typedef __u16 __sum16;
typedef __u32 __wsum;

#ifndef __always_inline
#define __always_inline inline __attribute__((always_inline))
#endif

#ifndef offsetof
#define offsetof(type, member) __builtin_offsetof(type, member)
#endif

#ifdef TCP_FP_HOST_TEST
#define SEC(NAME)
#else
#define SEC(NAME) __attribute__((section(NAME), used))
#endif

#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#define bpf_htons(x) __builtin_bswap16((__u16)(x))
#define bpf_ntohs(x) __builtin_bswap16((__u16)(x))
#define bpf_htonl(x) __builtin_bswap32((__u32)(x))
#define bpf_ntohl(x) __builtin_bswap32((__u32)(x))
#elif __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
#define bpf_htons(x) ((__u16)(x))
#define bpf_ntohs(x) ((__u16)(x))
#define bpf_htonl(x) ((__u32)(x))
#define bpf_ntohl(x) ((__u32)(x))
#else
#error "Unsupported byte order"
#endif

/* Linux UAPI 常量 */
#define TC_ACT_UNSPEC (-1)
#define ETH_HLEN 14U
#define ETH_P_IP 0x0800U
#define ETH_P_IPV6 0x86DDU
#define IPPROTO_TCP 6U
#define BPF_F_PSEUDO_HDR (1ULL << 4)

#define IPV4_HDR_LEN 20U
#define IPV6_HDR_LEN 40U
#define TCP_HDR_BASE_LEN 20U
#define TCP_OPT_LINUX_LEN 20U
#define TCP_OPT_MACOS_LEN 24U
#define TCP_SYN_OLD_LEN (TCP_HDR_BASE_LEN + TCP_OPT_LINUX_LEN) /* 40 */
#define TCP_SYN_NEW_LEN (TCP_HDR_BASE_LEN + TCP_OPT_MACOS_LEN) /* 44 */
#define TCP_SYN_GROW_BYTES (TCP_SYN_NEW_LEN - TCP_SYN_OLD_LEN) /* 4 */

#define TCP_FLAG_SYN 0x02U
/* 低 6 位为 FIN/SYN/RST/PSH/ACK/URG；仅允许纯 SYN（允许附带高 2 位 ECE/CWR，重写时清除） */
#define TCP_FLAG_CORE_MASK 0x3FU

#define IPV4_DF_FLAG 0x4000U
#define IPV4_FRAG_MASK 0x3FFFU

/* Linux UAPI struct __sk_buff（字段顺序与偏移与内核 ABI 严格一致） */
struct __sk_buff {
    __u32 len;
    __u32 pkt_type;
    __u32 mark;
    __u32 queue_mapping;
    __u32 protocol;
    __u32 vlan_present;
    __u32 vlan_tci;
    __u32 vlan_proto;
    __u32 priority;
    __u32 ingress_ifindex;
    __u32 ifindex;
    __u32 tc_index;
    __u32 cb[5];
    __u32 hash;
    __u32 tc_classid;
    __u32 data;
    __u32 data_end;
};

struct ethhdr {
    __u8 h_dest[6];
    __u8 h_source[6];
    __be16 h_proto;
} __attribute__((packed));

struct iphdr {
    __u8 version_ihl;
    __u8 tos;
    __be16 tot_len;
    __be16 id;
    __be16 frag_off;
    __u8 ttl;
    __u8 protocol;
    __sum16 check;
    __be32 saddr;
    __be32 daddr;
} __attribute__((packed));

struct ipv6hdr {
    __u8 vtc_flow[4];
    __be16 payload_len;
    __u8 nexthdr;
    __u8 hop_limit;
    __u8 saddr[16];
    __u8 daddr[16];
} __attribute__((packed));

struct tcphdr {
    __be16 source;
    __be16 dest;
    __be32 seq;
    __be32 ack_seq;
    __u8 doff_res;
    __u8 flags;
    __be16 window;
    __sum16 check;
    __be16 urg_ptr;
} __attribute__((packed));

_Static_assert(offsetof(struct __sk_buff, len) == 0, "__sk_buff.len offset mismatch");
_Static_assert(offsetof(struct __sk_buff, protocol) == 16, "__sk_buff.protocol offset mismatch");
_Static_assert(offsetof(struct __sk_buff, ingress_ifindex) == 36, "__sk_buff.ingress_ifindex offset mismatch");
_Static_assert(offsetof(struct __sk_buff, data) == 76, "__sk_buff.data offset mismatch");
_Static_assert(offsetof(struct __sk_buff, data_end) == 80, "__sk_buff.data_end offset mismatch");
_Static_assert(sizeof(struct ethhdr) == ETH_HLEN, "ethhdr size mismatch");
_Static_assert(sizeof(struct iphdr) == IPV4_HDR_LEN, "iphdr size mismatch");
_Static_assert(sizeof(struct ipv6hdr) == IPV6_HDR_LEN, "ipv6hdr size mismatch");
_Static_assert(sizeof(struct tcphdr) == TCP_HDR_BASE_LEN, "tcphdr size mismatch");

/* Linux UAPI BPF helper 绑定（宿主机单测模式下由测试桩提供实现） */
#ifdef TCP_FP_HOST_TEST
extern __u8 *host_skb_data(struct __sk_buff *skb);
extern __u8 *host_skb_data_end(struct __sk_buff *skb);
#define SKB_DATA(s) host_skb_data(s)
#define SKB_DATA_END(s) host_skb_data_end(s)
extern long bpf_skb_store_bytes(struct __sk_buff *skb, __u32 offset, const void *from, __u32 len, __u64 flags);
extern long bpf_l3_csum_replace(struct __sk_buff *skb, __u32 offset, __u64 from, __u64 to, __u64 size);
extern long bpf_l4_csum_replace(struct __sk_buff *skb, __u32 offset, __u64 from, __u64 to, __u64 flags);
extern __s64 bpf_csum_diff(__be32 *from, __u32 from_size, __be32 *to, __u32 to_size, __wsum seed);
extern long bpf_skb_change_tail(struct __sk_buff *skb, __u32 len, __u64 flags);
extern long bpf_skb_pull_data(struct __sk_buff *skb, __u32 len);
#else
#define SKB_DATA(s) ((__u8 *)(unsigned long)(s)->data)
#define SKB_DATA_END(s) ((__u8 *)(unsigned long)(s)->data_end)
static long (*bpf_skb_store_bytes)(struct __sk_buff *skb, __u32 offset, const void *from, __u32 len, __u64 flags) = (void *)9;
static long (*bpf_l3_csum_replace)(struct __sk_buff *skb, __u32 offset, __u64 from, __u64 to, __u64 size) = (void *)10;
static long (*bpf_l4_csum_replace)(struct __sk_buff *skb, __u32 offset, __u64 from, __u64 to, __u64 flags) = (void *)11;
static __s64 (*bpf_csum_diff)(__be32 *from, __u32 from_size, __be32 *to, __u32 to_size, __wsum seed) = (void *)28;
static long (*bpf_skb_change_tail)(struct __sk_buff *skb, __u32 len, __u64 flags) = (void *)38;
static long (*bpf_skb_pull_data)(struct __sk_buff *skb, __u32 len) = (void *)39;
#endif

union tcp_rewrite_buf {
    __u8 b[28];
    __be32 w[7];
};

static __always_inline int is_non_public_ipv4(__be32 daddr_be) {
    __u32 dst = bpf_ntohl(daddr_be);

    if ((dst & 0xFF000000U) == 0x00000000U) return 1; /* 0.0.0.0/8 */
    if ((dst & 0xFF000000U) == 0x0A000000U) return 1; /* 10.0.0.0/8 */
    if ((dst & 0xFFC00000U) == 0x64400000U) return 1; /* 100.64.0.0/10 */
    if ((dst & 0xFF000000U) == 0x7F000000U) return 1; /* 127.0.0.0/8 */
    if ((dst & 0xFFFF0000U) == 0xA9FE0000U) return 1; /* 169.254.0.0/16 */
    if ((dst & 0xFFF00000U) == 0xAC100000U) return 1; /* 172.16.0.0/12 */
    if ((dst & 0xFFFF0000U) == 0xC0A80000U) return 1; /* 192.168.0.0/16 */
    if ((dst & 0xF0000000U) == 0xE0000000U) return 1; /* 224.0.0.0/4 multicast */
    if ((dst & 0xF0000000U) == 0xF0000000U) return 1; /* 240.0.0.0/4 reserved */
    return 0;
}

static __always_inline int is_non_public_ipv6(const __u8 daddr[16]) {
    /* IANA 公网单播 IPv6 统一位于 2000::/3；跳过 ::1、ULA(fc00::/7)、link-local(fe80::/10)、多播(ff00::/8) 等 */
    return (daddr[0] & 0xE0U) != 0x20U;
}

static __always_inline int rewrite_syn_common(
    struct __sk_buff *skb,
    __u32 l3_off,
    __u32 l4_off,
    __u32 expected_len,
    int is_ipv6,
    __be16 old_v4_id,
    int clear_v4_id
) {
    __u8 *data = SKB_DATA(skb);
    __u8 *data_end = SKB_DATA_END(skb);

    if (data + expected_len > data_end) {
        return TC_ACT_UNSPEC;
    }

    struct tcphdr *tcph = (struct tcphdr *)(data + l4_off);
    __u8 *opts = data + l4_off + TCP_HDR_BASE_LEN;

    /* 仅匹配 40 字节标准 Linux TCP 头（doff=10 且低 4 位保留位/NS 均为 0）且纯 SYN（拒绝 SYN|PSH/URG/ACK/RST/FIN） */
    if (tcph->doff_res != 0xA0U) {
        return TC_ACT_UNSPEC;
    }
    if ((tcph->flags & TCP_FLAG_CORE_MASK) != TCP_FLAG_SYN) {
        return TC_ACT_UNSPEC;
    }

    /* 严格校验经典 20 字节 Linux SYN 选项布局：MSS(4) + SACK_PERM(2) + TS(10, TSecr=0) + NOP(1) + WScale(3) */
    if (opts[0] != 2U || opts[1] != 4U) return TC_ACT_UNSPEC;
    if (opts[4] != 4U || opts[5] != 2U) return TC_ACT_UNSPEC;
    if (opts[6] != 8U || opts[7] != 10U) return TC_ACT_UNSPEC;
    if (opts[12] != 0U || opts[13] != 0U || opts[14] != 0U || opts[15] != 0U) return TC_ACT_UNSPEC;
    if (opts[16] != 1U) return TC_ACT_UNSPEC;
    if (opts[17] != 3U || opts[18] != 3U) return TC_ACT_UNSPEC;

    /* 构造变更前后的 4 字节对齐对比块：[TCP offset 12..15] + [TCP options 20..43] */
    union tcp_rewrite_buf old_buf;
    union tcp_rewrite_buf new_buf;

    old_buf.b[0] = tcph->doff_res;
    old_buf.b[1] = tcph->flags;
    old_buf.b[2] = data[l4_off + 14];
    old_buf.b[3] = data[l4_off + 15];

    #pragma clang loop unroll(full)
    for (int i = 0; i < 20; i++) {
        old_buf.b[4 + i] = opts[i];
    }
    old_buf.b[24] = 0U;
    old_buf.b[25] = 0U;
    old_buf.b[26] = 0U;
    old_buf.b[27] = 0U;

    /* macOS (XNU) 目标字段：doff=11 (44B), flags=SYN (清除 ECE/CWR), window=65535 */
    new_buf.b[0] = 0xB0U;
    new_buf.b[1] = TCP_FLAG_SYN;
    new_buf.b[2] = 0xFFU;
    new_buf.b[3] = 0xFFU;

    /* macOS 24B Options: MSS(4), NOP(1), WScale(3), NOP(1), NOP(1), TS(10), SACK_PERM(2), EOL(1), EOL(1) */
    new_buf.b[4]  = 2U;
    new_buf.b[5]  = 4U;
    new_buf.b[6]  = opts[2];  /* MSS hi */
    new_buf.b[7]  = opts[3];  /* MSS lo */
    new_buf.b[8]  = 1U;       /* NOP */
    new_buf.b[9]  = 3U;       /* WScale kind */
    new_buf.b[10] = 3U;       /* WScale len */
    new_buf.b[11] = opts[19]; /* WScale value (由 sysctl 原生对齐为 6) */
    new_buf.b[12] = 1U;       /* NOP */
    new_buf.b[13] = 1U;       /* NOP */
    new_buf.b[14] = 8U;       /* Timestamp kind */
    new_buf.b[15] = 10U;      /* Timestamp len */
    new_buf.b[16] = opts[8];  /* TSval[0] */
    new_buf.b[17] = opts[9];  /* TSval[1] */
    new_buf.b[18] = opts[10]; /* TSval[2] */
    new_buf.b[19] = opts[11]; /* TSval[3] */
    new_buf.b[20] = 0U;       /* TSecr[0] */
    new_buf.b[21] = 0U;       /* TSecr[1] */
    new_buf.b[22] = 0U;       /* TSecr[2] */
    new_buf.b[23] = 0U;       /* TSecr[3] */
    new_buf.b[24] = 4U;       /* SACK_PERM kind */
    new_buf.b[25] = 2U;       /* SACK_PERM len */
    new_buf.b[26] = 0U;       /* EOL */
    new_buf.b[27] = 0U;       /* EOL padding */

    /* 在修改 skb 之前先算好校验和增量，避免任何半成品写入 */
    __s64 csum_diff = bpf_csum_diff(old_buf.w, sizeof(old_buf.w), new_buf.w, sizeof(new_buf.w), 0);
    if (csum_diff < 0) {
        return TC_ACT_UNSPEC;
    }

    /* 扩尾 4 字节（追加 4 个 0x00，不移动 TCP 固定头，保持 csum_start/csum_offset 稳定） */
    if (bpf_skb_change_tail(skb, expected_len + TCP_SYN_GROW_BYTES, 0) < 0) {
        return TC_ACT_UNSPEC;
    }

    /* 更新 L3 长度与 IPv4 首部校验和 */
    if (!is_ipv6) {
        __be16 old_tot = bpf_htons(IPV4_HDR_LEN + TCP_SYN_OLD_LEN);
        __be16 new_tot = bpf_htons(IPV4_HDR_LEN + TCP_SYN_NEW_LEN);
        bpf_skb_store_bytes(skb, l3_off + offsetof(struct iphdr, tot_len), &new_tot, sizeof(new_tot), 0);
        bpf_l3_csum_replace(skb, l3_off + offsetof(struct iphdr, check), old_tot, new_tot, sizeof(new_tot));

        if (clear_v4_id && old_v4_id != 0) {
            __be16 zero_id = 0;
            bpf_skb_store_bytes(skb, l3_off + offsetof(struct iphdr, id), &zero_id, sizeof(zero_id), 0);
            bpf_l3_csum_replace(skb, l3_off + offsetof(struct iphdr, check), old_v4_id, 0, sizeof(zero_id));
        }
    } else {
        __be16 new_plen = bpf_htons(TCP_SYN_NEW_LEN);
        bpf_skb_store_bytes(skb, l3_off + offsetof(struct ipv6hdr, payload_len), &new_plen, sizeof(new_plen), 0);
    }

    /* 写入新的 TCP offset 12..15 与 24B Options */
    bpf_skb_store_bytes(skb, l4_off + 12U, &new_buf.b[0], 4U, 0);
    bpf_skb_store_bytes(skb, l4_off + TCP_HDR_BASE_LEN, &new_buf.b[4], TCP_OPT_MACOS_LEN, 0);

    /* 同步更新 L4 伪首部长度差与正文增量（同时兼容 CHECKSUM_PARTIAL 与 CHECKSUM_NONE） */
    __be16 old_tcp_len = bpf_htons(TCP_SYN_OLD_LEN);
    __be16 new_tcp_len = bpf_htons(TCP_SYN_NEW_LEN);
    __u32 tcp_csum_off = l4_off + offsetof(struct tcphdr, check);

    bpf_l4_csum_replace(skb, tcp_csum_off, old_tcp_len, new_tcp_len, BPF_F_PSEUDO_HDR | sizeof(new_tcp_len));
    bpf_l4_csum_replace(skb, tcp_csum_off, 0, (__u64)(__u32)csum_diff, 0);

    return TC_ACT_UNSPEC;
}

static __always_inline int process_syn(struct __sk_buff *skb, __u32 l2_len) {
    /* 仅处理本机内核发起的出站包，绝不修改转发流量（如三层 VPN / 容器转发） */
    if (skb->ingress_ifindex != 0U) {
        return TC_ACT_UNSPEC;
    }

    __u16 proto = 0;
    if (l2_len == ETH_HLEN) {
        __u8 *data = SKB_DATA(skb);
        __u8 *data_end = SKB_DATA_END(skb);
        if (data + ETH_HLEN > data_end) {
            return TC_ACT_UNSPEC;
        }
        struct ethhdr *eth = (struct ethhdr *)data;
        proto = bpf_ntohs(eth->h_proto);
    } else {
        proto = bpf_ntohs((__be16)skb->protocol);
    }

    if (proto == ETH_P_IP) {
        __u32 expected_len = l2_len + IPV4_HDR_LEN + TCP_SYN_OLD_LEN;
        if (skb->len != expected_len) {
            return TC_ACT_UNSPEC;
        }

        if (SKB_DATA(skb) + expected_len > SKB_DATA_END(skb)) {
            if (bpf_skb_pull_data(skb, expected_len) < 0) {
                return TC_ACT_UNSPEC;
            }
        }

        __u8 *data = SKB_DATA(skb);
        __u8 *data_end = SKB_DATA_END(skb);
        if (data + expected_len > data_end) {
            return TC_ACT_UNSPEC;
        }

        struct iphdr *iph = (struct iphdr *)(data + l2_len);
        if (iph->version_ihl != 0x45U) return TC_ACT_UNSPEC;
        if (iph->protocol != IPPROTO_TCP) return TC_ACT_UNSPEC;
        if ((iph->frag_off & bpf_htons(IPV4_FRAG_MASK)) != 0U) return TC_ACT_UNSPEC;
        if (iph->tot_len != bpf_htons(IPV4_HDR_LEN + TCP_SYN_OLD_LEN)) return TC_ACT_UNSPEC;
        if (is_non_public_ipv4(iph->daddr)) return TC_ACT_UNSPEC;

        int df_set = (iph->frag_off & bpf_htons(IPV4_DF_FLAG)) != 0U;
        return rewrite_syn_common(skb, l2_len, l2_len + IPV4_HDR_LEN, expected_len, 0, iph->id, df_set);
    }

    if (proto == ETH_P_IPV6) {
        __u32 expected_len = l2_len + IPV6_HDR_LEN + TCP_SYN_OLD_LEN;
        if (skb->len != expected_len) {
            return TC_ACT_UNSPEC;
        }

        if (SKB_DATA(skb) + expected_len > SKB_DATA_END(skb)) {
            if (bpf_skb_pull_data(skb, expected_len) < 0) {
                return TC_ACT_UNSPEC;
            }
        }

        __u8 *data = SKB_DATA(skb);
        __u8 *data_end = SKB_DATA_END(skb);
        if (data + expected_len > data_end) {
            return TC_ACT_UNSPEC;
        }

        struct ipv6hdr *ip6h = (struct ipv6hdr *)(data + l2_len);
        if ((ip6h->vtc_flow[0] >> 4) != 6U) return TC_ACT_UNSPEC;
        if (ip6h->nexthdr != IPPROTO_TCP) return TC_ACT_UNSPEC;
        if (ip6h->payload_len != bpf_htons(TCP_SYN_OLD_LEN)) return TC_ACT_UNSPEC;
        if (is_non_public_ipv6(ip6h->daddr)) return TC_ACT_UNSPEC;

        return rewrite_syn_common(skb, l2_len, l2_len + IPV6_HDR_LEN, expected_len, 1, 0, 0);
    }

    return TC_ACT_UNSPEC;
}

SEC("tc_eth")
int tcp_fp_macos_eth(struct __sk_buff *skb) {
    return process_syn(skb, ETH_HLEN);
}

SEC("tc_l3")
int tcp_fp_macos_l3(struct __sk_buff *skb) {
    return process_syn(skb, 0U);
}

#ifndef TCP_FP_HOST_TEST
char _license[] SEC("license") = "GPL";
#endif
