#ifndef KX_SHADOW_RSP_H
#define KX_SHADOW_RSP_H

#include <stddef.h>
#include <stdint.h>

/* Timeout for one debugserver RSP exchange, so a wedged debugserver cannot
   hold the root helper forever. */
#define KX_SHADOW_RSP_TIMEOUT_SEC 3

int kx_rsp_send(int fd, const char *data);
char *kx_rsp_recv(int fd, char *buf, size_t bufsz);
int kx_rsp_connect(int port);
int kx_rsp_set_reg(int sock, int regnum, uint64_t val, char *buf, size_t bufsz);
int kx_rsp_get_reg(int sock, int regnum, uint64_t *val, char *buf, size_t bufsz);

#endif
