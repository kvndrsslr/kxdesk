// Platform layer for kxdesk: the small set of C/Objective-C helpers the local
// shadow and server-mode CLI still needs.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

uint32_t kx_uid(void);
uint32_t kx_console_uid(void);
bool kx_self_path(char* out, size_t cap);
int32_t kx_exec_status(const char* const argv[]);
int32_t kx_spawn_detached(const char* const argv[]);
bool kx_which(const char* name, char* out, size_t cap);
bool kx_env(const char* name, char* out, size_t cap);

/// One message to a unix stream socket, and its reply; see shadow.zig.
int64_t kx_socket_message(const char* path, const void* request, size_t request_size,
                          char* out, size_t cap);

/// lstat for path safety checks: 1 when present, 0 when absent, -1 on error.
int32_t kx_lstat(const char* path, uint32_t* mode, uint32_t* uid, uint32_t* gid);
bool kx_chmod_nofollow(const char* path, uint32_t mode);
bool kx_fsync_dir(const char* path);
bool kx_boot_id(char* out, size_t cap);
bool kx_real_path(const char* path, char* out, size_t cap);
bool kx_process_info(int32_t pid, int64_t* start_usec, uint32_t* uid, char* path, size_t cap);
bool kx_process_matches(int32_t pid, int64_t start_usec, const char* expected_path);
bool kx_socket_is_live(const char* path);
