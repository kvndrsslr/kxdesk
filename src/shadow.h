#ifndef KX_SHADOW_H
#define KX_SHADOW_H

#include <stdint.h>

/* Shared between the kxdesk CLI, the root loader and the arm64e Dock stub. */
#define KX_SHADOW_DP_MAGIC       0x4b58534841444f57ull /* KXSHADOW */
#define KX_SHADOW_PROTOCOL       "kxdesk-shadow/1"
#define KX_SHADOW_PROTOCOL_STEM  "kxdesk-shadow/"
#define KX_SHADOW_TAG_BIT        (1ull << 3) /* kCGSDisableShadowTagBit */
#define KX_SHADOW_SOCKET_DIR     "/var/run/kxdesk-shadow"
#define KX_SHADOW_SOCKET_FMT     "/var/run/kxdesk-shadow/%u/control.sock"

#define KX_SHADOW_ST_RUNNING     0
#define KX_SHADOW_ST_OK          1
#define KX_SHADOW_ST_FAIL        2

struct kx_shadow_dp {
    uint64_t magic;
    uint64_t dlsym;
    uint64_t status;
    uint32_t uid;
    uint32_t dock_pid;
    uint32_t remove_shadows; /* 1: shadow off, 0: shadow on */
    uint32_t reserved;
    char socket_path[108];
};

#endif
