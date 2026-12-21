/*
 * shadow_stub.c — the arm64e image mapped into Dock by kxdesk-shadow-helper.
 *
 * Built separately with clang -arch arm64e and linked without dyld fixups.
 * Every external call goes through a dlsym pointer supplied by the loader; the
 * stub must link with zero undefined symbols. It owns a unix socket and a sweep
 * thread, and toggles the WindowServer no-shadow tag bit on layer-0 windows.
 *
 * Entry contract: x0 = struct kx_shadow_dp * (see shadow.h).
 */

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

#include "shadow.h"

#define RTLD_DEFAULT ((void *)-2)
#define KX_CG_ALL_EXCLUDE_DESKTOP 0x10 /* kCGWindowListOptionAll | ExcludeDesktopElements */
#define KX_SWEEP_INTERVAL_US 100000
#define KX_CACHE_SIZE 512

typedef const void *CFTypeRef;
typedef const void *CFArrayRef;
typedef const void *CFDictionaryRef;
typedef const void *CFStringRef;
typedef const void *CFNumberRef;
typedef long CFIndex;
typedef unsigned char Boolean;

typedef struct {
    double x;
    double y;
    double width;
    double height;
} kx_cgrect;

typedef void *(*dlsym_fn)(void *, const char *);
typedef void *(*dlopen_fn)(const char *, int);
typedef int (*socket_fn)(int, int, int);
typedef int (*bind_fn)(int, const void *, socklen_t);
typedef int (*listen_fn)(int, int);
typedef int (*accept_fn)(int, void *, socklen_t *);
typedef ssize_t (*read_fn)(int, void *, size_t);
typedef ssize_t (*write_fn)(int, const void *, size_t);
typedef int (*close_fn)(int);
typedef int (*unlink_fn)(const char *);
typedef int (*chmod_fn)(const char *, mode_t);
typedef int (*setsockopt_fn)(int, int, int, const void *, socklen_t);
typedef int (*usleep_fn)(useconds_t);
typedef int (*pthread_create_fn)(pthread_t *, const void *, void *(*)(void *), void *);
typedef int (*pthread_detach_fn)(pthread_t);
typedef CFArrayRef (*CGWindowListCopyWindowInfo_fn)(uint32_t, uint32_t);
typedef CFIndex (*CFArrayGetCount_fn)(CFArrayRef);
typedef const void *(*CFArrayGetValueAtIndex_fn)(CFArrayRef, CFIndex);
typedef const void *(*CFDictionaryGetValue_fn)(CFDictionaryRef, const void *);
typedef Boolean (*CFNumberGetValue_fn)(CFNumberRef, CFIndex, void *);
typedef CFStringRef (*CFStringCreateWithCString_fn)(const void *, const char *, uint32_t);
typedef void (*CFRelease_fn)(CFTypeRef);
typedef bool (*CGRectMakeWithDictionaryRepresentation_fn)(CFDictionaryRef, kx_cgrect *);
typedef int (*SLSMainConnectionID_fn)(void);
typedef int (*SLSSetWindowTags_fn)(int, uint32_t, uint64_t *, int);
typedef int (*SLSClearWindowTags_fn)(int, uint32_t, uint64_t *, int);

static dlsym_fn p_dlsym;
static dlopen_fn p_dlopen;
static socket_fn p_socket;
static bind_fn p_bind;
static listen_fn p_listen;
static accept_fn p_accept;
static read_fn p_read;
static write_fn p_write;
static close_fn p_close;
static unlink_fn p_unlink;
static chmod_fn p_chmod;
static setsockopt_fn p_setsockopt;
static usleep_fn p_usleep;
static pthread_create_fn p_pthread_create;
static pthread_detach_fn p_pthread_detach;
static CGWindowListCopyWindowInfo_fn p_CGWindowListCopyWindowInfo;
static CFArrayGetCount_fn p_CFArrayGetCount;
static CFArrayGetValueAtIndex_fn p_CFArrayGetValueAtIndex;
static CFDictionaryGetValue_fn p_CFDictionaryGetValue;
static CFNumberGetValue_fn p_CFNumberGetValue;
static CFStringCreateWithCString_fn p_CFStringCreateWithCString;
static CFRelease_fn p_CFRelease;
static CGRectMakeWithDictionaryRepresentation_fn p_CGRectMakeWithDictionaryRepresentation;
static SLSMainConnectionID_fn p_SLSMainConnectionID;
static SLSSetWindowTags_fn p_SLSSetWindowTags;
static SLSClearWindowTags_fn p_SLSClearWindowTags;

static void *g_sky_handle, *g_cg_handle, *g_cf_handle;
static CFStringRef g_key_pid, g_key_layer, g_key_bounds, g_key_number;
static char g_socket_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
static int g_listener = -1;
static int g_cid;
static uint32_t g_dock_pid;
static volatile int g_remove_shadows;
static volatile uint32_t g_mode_epoch = 1;
static volatile int g_quit;
static volatile int g_force_sweep;
static volatile uint32_t g_tagged;
static volatile uint32_t g_windows;

static size_t stub_len(const char *s)
{
    size_t n = 0;
    while (s[n]) n++;
    return n;
}

static void stub_zero(void *dst, size_t n)
{
    volatile unsigned char *p = (volatile unsigned char *)dst;
    while (n--) *p++ = 0;
}

static void stub_copy(void *dst, const void *src, size_t n)
{
    volatile unsigned char *d = (volatile unsigned char *)dst;
    const unsigned char *s = (const unsigned char *)src;
    while (n--) *d++ = *s++;
}

/* Compiler-generated aggregate copies go through these local definitions, so
   the blob never acquires a libc relocation. */
#undef memcpy
#undef memset
void *memcpy(void *dst, const void *src, size_t n)
{
    stub_copy(dst, src, n);
    return dst;
}

void *memset(void *dst, int c, size_t n)
{
    unsigned char *d = (unsigned char *)dst;
    while (n--) *d++ = (unsigned char)c;
    return dst;
}

static bool stub_eq(const char *a, const char *b)
{
    while (*a && *a == *b) {
        a++;
        b++;
    }
    return *a == *b;
}

static void copy_path(char *dst, const char *src, size_t cap)
{
    size_t i = 0;
    while (i + 1 < cap && src[i]) {
        dst[i] = src[i];
        i++;
    }
    dst[i] = 0;
}

#if __has_feature(ptrauth_calls)
static inline void *sign_raw(void *p)
{
    return __builtin_ptrauth_sign_unauthenticated(p, 0, 0);
}
#else
static inline void *sign_raw(void *p)
{
    return p;
}
#endif

static void *resolve_symbol(const char *name)
{
    void *p = p_dlsym(RTLD_DEFAULT, name);
    if (p) return p;
    if (!p_dlopen) return 0;
    if (!g_sky_handle) {
        g_sky_handle = p_dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", 1);
    }
    if (g_sky_handle) {
        p = p_dlsym(g_sky_handle, name);
        if (p) return p;
    }
    if (!g_cg_handle) {
        g_cg_handle = p_dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", 1);
    }
    if (g_cg_handle) {
        p = p_dlsym(g_cg_handle, name);
        if (p) return p;
    }
    if (!g_cf_handle) {
        g_cf_handle = p_dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", 1);
    }
    if (g_cf_handle) p = p_dlsym(g_cf_handle, name);
    return p;
}

#define RESOLVE(var, name)                                                        \
    do {                                                                          \
        var = (__typeof__(var))resolve_symbol(name);                              \
        if (!var) return false;                                                   \
    } while (0)

static bool resolve_all(uint64_t raw_dlsym)
{
    p_dlsym = (dlsym_fn)sign_raw((void *)raw_dlsym);
    p_dlopen = (dlopen_fn)p_dlsym(RTLD_DEFAULT, "dlopen");

    RESOLVE(p_socket, "socket");
    RESOLVE(p_bind, "bind");
    RESOLVE(p_listen, "listen");
    RESOLVE(p_accept, "accept");
    RESOLVE(p_read, "read");
    RESOLVE(p_write, "write");
    RESOLVE(p_close, "close");
    RESOLVE(p_unlink, "unlink");
    RESOLVE(p_chmod, "chmod");
    RESOLVE(p_setsockopt, "setsockopt");
    RESOLVE(p_usleep, "usleep");
    RESOLVE(p_pthread_create, "pthread_create");
    RESOLVE(p_pthread_detach, "pthread_detach");

    RESOLVE(p_CGWindowListCopyWindowInfo, "CGWindowListCopyWindowInfo");
    RESOLVE(p_CFArrayGetCount, "CFArrayGetCount");
    RESOLVE(p_CFArrayGetValueAtIndex, "CFArrayGetValueAtIndex");
    RESOLVE(p_CFDictionaryGetValue, "CFDictionaryGetValue");
    RESOLVE(p_CFNumberGetValue, "CFNumberGetValue");
    RESOLVE(p_CFStringCreateWithCString, "CFStringCreateWithCString");
    RESOLVE(p_CFRelease, "CFRelease");
    RESOLVE(p_CGRectMakeWithDictionaryRepresentation, "CGRectMakeWithDictionaryRepresentation");

    RESOLVE(p_SLSMainConnectionID, "SLSMainConnectionID");
    RESOLVE(p_SLSSetWindowTags, "SLSSetWindowTags");
    RESOLVE(p_SLSClearWindowTags, "SLSClearWindowTags");

    g_key_pid = p_CFStringCreateWithCString(0, "kCGWindowOwnerPID", 0x08000100);
    g_key_layer = p_CFStringCreateWithCString(0, "kCGWindowLayer", 0x08000100);
    g_key_bounds = p_CFStringCreateWithCString(0, "kCGWindowBounds", 0x08000100);
    g_key_number = p_CFStringCreateWithCString(0, "kCGWindowNumber", 0x08000100);
    return g_key_pid && g_key_layer && g_key_bounds && g_key_number;
}

static int scan_windows(uint32_t *out, int cap)
{
    CFArrayRef list = p_CGWindowListCopyWindowInfo(KX_CG_ALL_EXCLUDE_DESKTOP, 0);
    if (!list) return 0;

    int count = 0;
    CFIndex total = p_CFArrayGetCount(list);
    for (CFIndex i = 0; i < total && count < cap; i++) {
        CFDictionaryRef window = (CFDictionaryRef)p_CFArrayGetValueAtIndex(list, i);
        if (!window) continue;

        CFNumberRef owner = (CFNumberRef)p_CFDictionaryGetValue(window, g_key_pid);
        if (!owner) continue;
        int64_t owner_pid = 0;
        if (!p_CFNumberGetValue(owner, 4, &owner_pid)) continue;
        if (owner_pid <= 0 || (uint32_t)owner_pid == g_dock_pid) continue;

        CFNumberRef layer = (CFNumberRef)p_CFDictionaryGetValue(window, g_key_layer);
        if (!layer) continue;
        int64_t level = 1;
        if (!p_CFNumberGetValue(layer, 4, &level) || level != 0) continue;

        CFDictionaryRef bounds = (CFDictionaryRef)p_CFDictionaryGetValue(window, g_key_bounds);
        if (bounds) {
            kx_cgrect rect;
            if (!p_CGRectMakeWithDictionaryRepresentation(bounds, &rect)) continue;
            if (rect.width <= 0 || rect.height <= 0) continue;
        }

        CFNumberRef number = (CFNumberRef)p_CFDictionaryGetValue(window, g_key_number);
        if (!number) continue;
        int64_t wid = 0;
        if (!p_CFNumberGetValue(number, 4, &wid) || wid <= 0 || wid > 0xffffffffLL) continue;

        uint32_t id = (uint32_t)wid;
        bool duplicate = false;
        for (int j = 0; j < count; j++) {
            if (out[j] == id) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) out[count++] = id;
    }

    p_CFRelease((CFTypeRef)list);
    return count;
}

static bool cache_has(const uint32_t *cache, uint32_t count, uint32_t id)
{
    for (uint32_t i = 0; i < count; i++) {
        if (cache[i] == id) return true;
    }
    return false;
}

static void sweep_set(uint32_t *cache, uint32_t *cache_count)
{
    uint32_t ids[KX_CACHE_SIZE];
    int n = scan_windows(ids, KX_CACHE_SIZE);
    g_windows = (uint32_t)n;

    /* Drop cached ids whose windows are gone, so `tagged` tracks the current
       desk and a reused window id is never treated as already tagged. */
    uint32_t kept = 0;
    for (uint32_t i = 0; i < *cache_count; i++) {
        uint32_t id = cache[i];
        bool present = false;
        for (int j = 0; j < n; j++) {
            if (ids[j] == id) {
                present = true;
                break;
            }
        }
        if (present) cache[kept++] = id;
    }
    *cache_count = kept;

    uint64_t tag = KX_SHADOW_TAG_BIT;
    for (int i = 0; i < n; i++) {
        uint32_t id = ids[i];
        if (cache_has(cache, *cache_count, id)) continue;
        if (p_SLSSetWindowTags(g_cid, id, &tag, 64) != 0) continue;
        if (*cache_count < KX_CACHE_SIZE) cache[(*cache_count)++] = id;
    }
    g_tagged = *cache_count;
}

static void sweep_clear(void)
{
    uint32_t ids[KX_CACHE_SIZE];
    int n = scan_windows(ids, KX_CACHE_SIZE);
    g_windows = (uint32_t)n;

    uint64_t tag = KX_SHADOW_TAG_BIT;
    for (int i = 0; i < n; i++) {
        p_SLSClearWindowTags(g_cid, ids[i], &tag, 64);
    }
    g_tagged = 0;
}

static size_t append_str(char *dst, size_t cap, size_t pos, const char *s)
{
    while (*s && pos + 1 < cap) dst[pos++] = *s++;
    dst[pos] = 0;
    return pos;
}

static size_t append_u32(char *dst, size_t cap, size_t pos, uint32_t value)
{
    char tmp[10];
    size_t n = 0;
    if (value == 0) {
        tmp[n++] = '0';
    } else {
        while (value > 0 && n < sizeof(tmp)) {
            tmp[n++] = (char)('0' + value % 10);
            value /= 10;
        }
    }
    while (n > 0 && pos + 1 < cap) dst[pos++] = tmp[--n];
    dst[pos] = 0;
    return pos;
}

static void send_reply(int fd, const char *reply)
{
    size_t len = stub_len(reply);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = p_write(fd, reply + sent, len - sent);
        if (n <= 0) break;
        sent += (size_t)n;
    }
}

static void handle_client(int fd)
{
    struct timeval timeout = {.tv_sec = 2, .tv_usec = 0};
    p_setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    p_setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    int one = 1;
    p_setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

    char request[128];
    size_t len = 0;
    while (len + 1 < sizeof(request)) {
        ssize_t n = p_read(fd, request + len, 1);
        if (n <= 0) break;
        if (request[len] == '\n') break;
        len++;
    }
    request[len] = 0;
    while (len > 0 && (request[len - 1] == '\r' || request[len - 1] == ' ' || request[len - 1] == '\t')) {
        request[--len] = 0;
    }
    while (len > 0 && (request[0] == ' ' || request[0] == '\t')) {
        for (size_t i = 1; i <= len; i++) request[i - 1] = request[i];
        len--;
    }

    char reply[160];
    if (stub_eq(request, "PING")) {
        send_reply(fd, "OK " KX_SHADOW_PROTOCOL "\n");
    } else if (stub_eq(request, "STATUS")) {
        size_t pos = 0;
        pos = append_str(reply, sizeof(reply), pos, "OK mode=");
        pos = append_str(reply, sizeof(reply), pos, __atomic_load_n(&g_remove_shadows, __ATOMIC_RELAXED) ? "off" : "on");
        pos = append_str(reply, sizeof(reply), pos, " tagged=");
        pos = append_u32(reply, sizeof(reply), pos, __atomic_load_n(&g_tagged, __ATOMIC_RELAXED));
        pos = append_str(reply, sizeof(reply), pos, " windows=");
        pos = append_u32(reply, sizeof(reply), pos, __atomic_load_n(&g_windows, __ATOMIC_RELAXED));
        pos = append_str(reply, sizeof(reply), pos, "\n");
        send_reply(fd, reply);
    } else if (stub_eq(request, "MODE off")) {
        __atomic_store_n(&g_remove_shadows, 1, __ATOMIC_RELAXED);
        __atomic_add_fetch(&g_mode_epoch, 1, __ATOMIC_RELAXED);
        send_reply(fd, "OK mode=off\n");
    } else if (stub_eq(request, "MODE on")) {
        __atomic_store_n(&g_remove_shadows, 0, __ATOMIC_RELAXED);
        __atomic_add_fetch(&g_mode_epoch, 1, __ATOMIC_RELAXED);
        send_reply(fd, "OK mode=on\n");
    } else if (stub_eq(request, "RESTORE")) {
        __atomic_store_n(&g_remove_shadows, 0, __ATOMIC_RELAXED);
        __atomic_add_fetch(&g_mode_epoch, 1, __ATOMIC_RELAXED);
        __atomic_store_n(&g_force_sweep, 1, __ATOMIC_RELAXED);
        send_reply(fd, "OK\n");
    } else if (stub_eq(request, "SWEEP")) {
        __atomic_store_n(&g_force_sweep, 1, __ATOMIC_RELAXED);
        send_reply(fd, "OK\n");
    } else if (stub_eq(request, "QUIT")) {
        __atomic_store_n(&g_remove_shadows, 0, __ATOMIC_RELAXED);
        __atomic_add_fetch(&g_mode_epoch, 1, __ATOMIC_RELAXED);
        __atomic_store_n(&g_force_sweep, 1, __ATOMIC_RELAXED);
        __atomic_store_n(&g_quit, 1, __ATOMIC_RELAXED);
        send_reply(fd, "OK\n");
    } else {
        send_reply(fd, "ERR unknown\n");
    }
}

static void *sweep_main(void *arg)
{
    (void)arg;
    uint32_t cache[KX_CACHE_SIZE];
    uint32_t cache_count = 0;
    uint32_t last_epoch = 0;
    int last_mode = -1;
    uint32_t ticks = 0;

    while (!__atomic_load_n(&g_quit, __ATOMIC_RELAXED)) {
        int mode = __atomic_load_n(&g_remove_shadows, __ATOMIC_RELAXED);
        uint32_t epoch = __atomic_load_n(&g_mode_epoch, __ATOMIC_RELAXED);
        int force = __atomic_exchange_n(&g_force_sweep, 0, __ATOMIC_RELAXED);

        if (force || epoch != last_epoch || mode != last_mode) {
            last_epoch = epoch;
            last_mode = mode;
            cache_count = 0;
            ticks = 0;
            if (mode) {
                sweep_set(cache, &cache_count);
            } else {
                sweep_clear();
            }
        } else if (mode) {
            if (ticks % 40 == 0) cache_count = 0;
            sweep_set(cache, &cache_count);
        }
        ticks++;
        p_usleep(KX_SWEEP_INTERVAL_US);
    }

    sweep_clear();
    p_unlink(g_socket_path);
    return 0;
}

static void *accept_main(void *arg)
{
    (void)arg;
    int listener = g_listener;
    while (!__atomic_load_n(&g_quit, __ATOMIC_RELAXED)) {
        int fd = p_accept(listener, 0, 0);
        if (fd < 0) {
            if (__atomic_load_n(&g_quit, __ATOMIC_RELAXED)) break;
            continue;
        }
        handle_client(fd);
        p_close(fd);
        if (__atomic_load_n(&g_quit, __ATOMIC_RELAXED)) break;
    }
    p_close(listener);
    return 0;
}

static bool prepare_socket(const char *path, uint32_t uid, uint32_t dock_pid, int remove_shadows)
{
    (void)uid;
    copy_path(g_socket_path, path, sizeof(g_socket_path));
    g_dock_pid = dock_pid;
    __atomic_store_n(&g_remove_shadows, remove_shadows, __ATOMIC_RELAXED);

    g_cid = p_SLSMainConnectionID();

    int fd = p_socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return false;
    p_unlink(g_socket_path);

    struct sockaddr_un addr;
    stub_zero(&addr, sizeof(addr));
    addr.sun_family = AF_UNIX;
    size_t path_len = stub_len(g_socket_path);
    if (path_len == 0 || path_len >= sizeof(addr.sun_path)) {
        p_close(fd);
        return false;
    }
    stub_copy(addr.sun_path, g_socket_path, path_len + 1);
    socklen_t addr_len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + path_len + 1);
    if (p_bind(fd, &addr, addr_len) != 0 || p_listen(fd, 8) != 0) {
        p_close(fd);
        return false;
    }
    p_chmod(g_socket_path, 0600);
    g_listener = fd;
    return true;
}

__attribute__((noreturn, used)) void shadow_entry(struct kx_shadow_dp *dp)
{
    if (!dp || dp->magic != KX_SHADOW_DP_MAGIC || !dp->dlsym) {
        if (dp) dp->status = KX_SHADOW_ST_FAIL;
        for (;;) {}
    }

    uint64_t raw_dlsym = dp->dlsym;
    char path[sizeof(((struct kx_shadow_dp *)0)->socket_path)];
    copy_path(path, dp->socket_path, sizeof(path));
    uint32_t uid = dp->uid;
    uint32_t dock_pid = dp->dock_pid;
    uint32_t remove_shadows = dp->remove_shadows;

    dp->status = 0xA1;
    if (!resolve_all(raw_dlsym) || !prepare_socket(path, uid, dock_pid, (int)remove_shadows)) {
        dp->status = KX_SHADOW_ST_FAIL;
        for (;;) {}
    }

    pthread_t sweep_thread, accept_thread;
    if (p_pthread_create(&sweep_thread, 0, sweep_main, 0) != 0 ||
        p_pthread_create(&accept_thread, 0, accept_main, 0) != 0) {
        dp->status = KX_SHADOW_ST_FAIL;
        for (;;) {}
    }
    p_pthread_detach(sweep_thread);
    p_pthread_detach(accept_thread);
    dp->status = KX_SHADOW_ST_OK;
    for (;;) {}
}

__attribute__((noreturn, used)) void shadow_spin(void)
{
    for (;;) {}
}
