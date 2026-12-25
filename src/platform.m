#import <AppKit/AppKit.h>

#include <Carbon/Carbon.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreAudio/AudioHardwareTapping.h>
#include <CoreAudio/CATapDescription.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CGSession.h>
#include <CoreServices/CoreServices.h>
#include <CoreText/CoreText.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <IOKit/hidsystem/ev_keymap.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <bootstrap.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/message.h>
#include <math.h>
#include <net/if.h>
#include <net/if_media.h>
#include <net/route.h>
#include <netdb.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char** environ;

#include "platform.h"

/// Mach messages carry the NUL-separated request/event block as one OOL blob:
/// `key\0value\0...\0` or `CMD\0verb\0...\0`.
struct kx_mach_message {
  mach_msg_header_t header;
  mach_msg_size_t msgh_descriptor_count;
  mach_msg_ool_descriptor_t descriptor;
};

struct kx_mach_buffer {
  struct kx_mach_message message;
  mach_msg_trailer_t trailer;
};

uint32_t kx_bootstrap_lookup(const char* name) {
  mach_port_t bs_port;
  if (task_get_special_port(mach_task_self(), TASK_BOOTSTRAP_PORT, &bs_port) != KERN_SUCCESS) {
    return 0;
  }

  mach_port_t port;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  if (bootstrap_look_up(bs_port, name, &port) != KERN_SUCCESS) {
    return 0;
  }
#pragma clang diagnostic pop

  return (uint32_t)port;
}

void kx_port_release(uint32_t port) {
  if (port) mach_port_deallocate(mach_task_self(), (mach_port_t)port);
}

uint32_t kx_server_register(const char* name) {
  mach_port_name_t task = mach_task_self();

  mach_port_t port;
  if (mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port) != KERN_SUCCESS) {
    return 0;
  }

  struct mach_port_limits limits = { .mpl_qlimit = MACH_PORT_QLIMIT_LARGE };
  if (mach_port_set_attributes(task,
                               port,
                               MACH_PORT_LIMITS_INFO,
                               (mach_port_info_t)&limits,
                               MACH_PORT_LIMITS_INFO_COUNT) != KERN_SUCCESS) {
    return 0;
  }

  if (mach_port_insert_right(task, port, port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
    return 0;
  }

  mach_port_t bs_port;
  if (task_get_special_port(task, TASK_BOOTSTRAP_PORT, &bs_port) != KERN_SUCCESS) {
    return 0;
  }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  if (bootstrap_register(bs_port, (char*)name, port) != KERN_SUCCESS) {
    return 0;
  }
#pragma clang diagnostic pop

  return (uint32_t)port;
}

uint32_t kx_uid(void) {
  return (uint32_t)getuid();
}

uint32_t kx_console_uid(void) {
  SCDynamicStoreRef store = SCDynamicStoreCreate(kCFAllocatorDefault, CFSTR("kxdesk"), NULL, NULL);
  if (!store) return 0;
  uid_t uid = 0;
  CFStringRef user = SCDynamicStoreCopyConsoleUser(store, &uid, NULL);
  uint32_t result = (uint32_t)uid;
  if (user) {
    char name[128];
    if (CFStringGetCString(user, name, sizeof(name), kCFStringEncodingUTF8) &&
        strcmp(name, "loginwindow") == 0) {
      result = 0;
    }
    CFRelease(user);
  }
  CFRelease(store);
  return result;
}

bool kx_self_path(char* out, size_t cap) {
  if (!out || cap == 0) return false;
  uint32_t size = (uint32_t)cap;
  if (_NSGetExecutablePath(out, &size) != 0) return false;
  out[cap - 1] = '\0';
  return true;
}

/// Receive one message, waiting at most `timeout_ms` milliseconds; false when the
/// wait elapsed instead, in which case no message was received and there is nothing
/// to destroy. This is the vendored `mach_receive_message` with a caller-chosen
/// timeout (its own is fixed at a second), and the buffer is zeroed first, as there,
/// so a failed receive leaves `address` NULL rather than stale.
static bool kx_server_receive(uint32_t port, struct kx_mach_buffer* buffer,
                              uint32_t timeout_ms) {
  *buffer = (struct kx_mach_buffer) { 0 };

  mach_msg_return_t rc = mach_msg(&buffer->message.header,
                                  MACH_RCV_MSG | (timeout_ms ? MACH_RCV_TIMEOUT : 0),
                                  0,
                                  sizeof(struct kx_mach_buffer),
                                  (mach_port_t)port,
                                  timeout_ms ? (mach_msg_timeout_t)timeout_ms
                                             : MACH_MSG_TIMEOUT_NONE,
                                  MACH_PORT_NULL                  );

  if (rc != MACH_MSG_SUCCESS) {
    buffer->message.descriptor.address = NULL;
    return false;
  }

  return true;
}

void kx_server_serve(uint32_t port, kx_handler handler, kx_timer timer) {
  // A receive that blocks until a message arrives or the timer says it has
  // something to do; with no timer running the wait is infinite, so an idle daemon
  // wakes for nothing at all.
  struct kx_mach_buffer buffer;
  for (;;) {
    // Asked before the wait rather than after it, so the timer's own work - and
    // anything it has to show - happens before the loop commits to blocking.
    uint32_t wait_ms = timer ? timer() : 0;

    if (!kx_server_receive(port, &buffer, wait_ms)) continue;

    const char* env = buffer.message.descriptor.address;
    if (!env) continue;

    handler(env, (uint32_t)buffer.message.header.msgh_remote_port);
    mach_msg_destroy(&buffer.message.header);
  }
}

int32_t kx_post(uint32_t port, const char* argv, size_t len) {
  if (!port || !argv) return -1;

  // A one-way send: no response port is named, so the receiver's
  // `msgh_remote_port` comes back as MACH_PORT_NULL and the reply rules in
  // `control.zig` know there is nowhere to answer.
  struct kx_mach_message msg = { 0 };
  msg.header.msgh_remote_port = (mach_port_t)port;
  msg.header.msgh_bits = MACH_MSGH_BITS_SET(MACH_MSG_TYPE_COPY_SEND
                                            & MACH_MSGH_BITS_REMOTE_MASK,
                                            0,
                                            0,
                                            MACH_MSGH_BITS_COMPLEX       );
  msg.header.msgh_size = sizeof(struct kx_mach_message);
  msg.msgh_descriptor_count = 1;
  msg.descriptor.address = (void*)argv;
  msg.descriptor.size = (mach_msg_size_t)len;
  msg.descriptor.copy = MACH_MSG_VIRTUAL_COPY;
  msg.descriptor.deallocate = false;
  msg.descriptor.type = MACH_MSG_OOL_DESCRIPTOR;

  mach_msg_return_t rc = mach_msg(&msg.header,
                                  MACH_SEND_MSG,
                                  sizeof(struct kx_mach_message),
                                  0,
                                  MACH_PORT_NULL,
                                  MACH_MSG_TIMEOUT_NONE,
                                  MACH_PORT_NULL                  );
  return rc == KERN_SUCCESS ? 0 : -1;
}

uint32_t kx_port_copy(uint32_t port) {
  if (!port) return 0;

  // A reference, rather than a second name: the send right is already in this
  // task under this name, and the receive loop's `mach_msg_destroy` will
  // deallocate one reference to it as soon as the handler returns.
  if (mach_port_mod_refs(mach_task_self(), (mach_port_t)port,
                         MACH_PORT_RIGHT_SEND, 1) != KERN_SUCCESS) {
    return 0;
  }

  return port;
}

int32_t kx_send(uint32_t port, const char* argv, size_t len, char* out, size_t cap,
                uint32_t timeout_ms) {
  if (!port) return -1;

  // Nothing here is shared between callers: each send owns its response port
  // and buffer, so one slow response cannot hold up every other sender.
  mach_port_name_t task = mach_task_self();
  mach_port_t response_port = MACH_PORT_NULL;
  if (mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &response_port) != KERN_SUCCESS) return -1;
  if (mach_port_insert_right(task, response_port, response_port,
                             MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS) {
    mach_port_mod_refs(task, response_port, MACH_PORT_RIGHT_RECEIVE, -1);
    return -1;
  }

  struct kx_mach_message msg = { 0 };
  msg.header.msgh_remote_port = (mach_port_t)port;
  msg.header.msgh_local_port = response_port;
  msg.header.msgh_id = response_port;
  msg.header.msgh_bits = MACH_MSGH_BITS_SET(MACH_MSG_TYPE_COPY_SEND,
                                            MACH_MSG_TYPE_MAKE_SEND,
                                            0,
                                            MACH_MSGH_BITS_COMPLEX       );
  msg.header.msgh_size = sizeof(struct kx_mach_message);
  msg.msgh_descriptor_count = 1;
  msg.descriptor.address = (void*)argv;
  msg.descriptor.size = (mach_msg_size_t)len;
  msg.descriptor.copy = MACH_MSG_VIRTUAL_COPY;
  msg.descriptor.deallocate = false;
  msg.descriptor.type = MACH_MSG_OOL_DESCRIPTOR;

  int32_t written = -1;
  if (mach_msg(&msg.header, MACH_SEND_MSG, sizeof(struct kx_mach_message), 0,
               MACH_PORT_NULL, MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL) == KERN_SUCCESS) {
    struct kx_mach_buffer buffer = { 0 };
    mach_msg_return_t received = mach_msg(&buffer.message.header,
                                          MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                                          0,
                                          sizeof(struct kx_mach_buffer),
                                          response_port,
                                          timeout_ms,
                                          MACH_PORT_NULL               );
    // -1 says the message was never sent, -2 says it was sent but this long
    // went by without an answer. The daemon answers from a worker task, so the
    // two are different failures and the caller reports them differently.
    written = -2;
    if (received == MACH_MSG_SUCCESS && buffer.message.descriptor.address) {
      const char* response = (const char*)buffer.message.descriptor.address;

      // The reply is a block, not a C string: the daemon answers with
      // `OK\0<payload>`, so the whole thing has to be copied and only the
      // terminating NUL dropped. Going through `strlen` would stop at the tag of
      // a framed reply.
      size_t length = (size_t)buffer.message.descriptor.size;
      while (length > 0 && response[length - 1] == '\0') length--;

      if (out && cap > 0) {
        size_t copied = length < cap - 1 ? length : cap - 1;
        memcpy(out, response, copied);
        out[copied] = '\0';
      }
      written = (int32_t)length;
      mach_msg_destroy(&buffer.message.header);
    }
  }

  mach_port_mod_refs(task, response_port, MACH_PORT_RIGHT_RECEIVE, -1);
  mach_port_deallocate(task, response_port);
  return written;
}

int32_t kx_exec_status(const char* const argv[]) {
  if (!argv || !argv[0]) return -1;

  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
  posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

  pid_t pid = 0;
  int rc = posix_spawn(&pid, argv[0], &actions, NULL, (char* const*)argv, environ);
  posix_spawn_file_actions_destroy(&actions);
  if (rc != 0) return -1;

  int status = 0;
  while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
  }

  if (WIFEXITED(status)) return WEXITSTATUS(status);
  return -1;
}

int32_t kx_spawn_detached(const char* const argv[]) {
  if (!argv || !argv[0]) return -1;

  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; ++fd) {
    posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0);
  }

  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID);

  pid_t pid = 0;
  int rc = posix_spawn(&pid, argv[0], &actions, &attributes, (char* const*)argv, environ);
  posix_spawnattr_destroy(&attributes);
  posix_spawn_file_actions_destroy(&actions);
  if (rc != 0) return -1;

  return (int32_t)pid;
}

bool kx_reap(int32_t pid) {
  if (pid <= 0) return true;

  int status = 0;
  pid_t reaped;
  do {
    reaped = waitpid((pid_t)pid, &status, WNOHANG);
  } while (reaped < 0 && errno == EINTR);

  // ECHILD is a child that is not this process's any more - reparented, or already
  // reaped by whoever started it - which is as gone as one reaped here.
  return reaped == (pid_t)pid || (reaped < 0 && errno == ECHILD);
}

bool kx_which(const char* name, char* out, size_t cap) {
  if (!name || !out || cap == 0) return false;

  if (strchr(name, '/') != NULL) {
    if (strlen(name) >= cap || access(name, X_OK) != 0) return false;
    strcpy(out, name);
    return true;
  }

  const char* path = getenv("PATH");
  if (path) {
    const char* start = path;
    for (;;) {
      const char* end = strchr(start, ':');
      size_t len = end ? (size_t)(end - start) : strlen(start);
      int written = len == 0 ? snprintf(out, cap, "./%s", name)
                             : snprintf(out, cap, "%.*s/%s", (int)len, start, name);
      if (written > 0 && (size_t)written < cap && access(out, X_OK) == 0) return true;
      if (!end) break;
      start = end + 1;
    }
  }

  // Tern installs its launcher here, and launchd's PATH has no home directory in
  // it; a user-local install is tried before the system-wide prefixes.
  const char* home = getenv("HOME");
  if (home && home[0]) {
    int written = snprintf(out, cap, "%s/.local/bin/%s", home, name);
    if (written > 0 && (size_t)written < cap && access(out, X_OK) == 0) return true;
  }

  static const char* const prefixes[] = {"/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", NULL};
  for (size_t i = 0; prefixes[i]; ++i) {
    int written = snprintf(out, cap, "%s/%s", prefixes[i], name);
    if (written > 0 && (size_t)written < cap && access(out, X_OK) == 0) return true;
  }

  return false;
}

bool kx_env(const char* name, char* out, size_t cap) {
  const char* value = getenv(name);
  if (!value || !*value || strlen(value) >= cap) return false;
  strcpy(out, value);
  return true;
}

/* Connect to `path` and write `request` whole, for the two calls below that
 * differ only in what they read back. Returns the connected descriptor, or -1
 * at the first failure; the caller closes it. */
static int kx_unix_connect(const char* path, const void* request, size_t request_size) {
  if (!path || !request) return -1;

  struct sockaddr_un address;
  memset(&address, 0, sizeof(address));
  address.sun_family = AF_UNIX;
  if (strlen(path) >= sizeof(address.sun_path)) return -1;
  strcpy(address.sun_path, path);

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd == -1) return -1;

  /* A peer that has gone away must fail the write, not kill the daemon: on
   * macOS the per-socket option is how that is asked for (`MSG_NOSIGNAL` is
   * not available here, and the global `SIGPIPE` disposition is not this
   * function's to change). */
  int one = 1;
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

  if (connect(fd, (const struct sockaddr*)&address, sizeof(address)) != 0) {
    close(fd);
    return -1;
  }

  size_t sent = 0;
  while (sent < request_size) {
    ssize_t n = send(fd, (const char*)request + sent, request_size - sent, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    sent += (size_t)n;
  }

  return fd;
}

int64_t kx_socket_message(const char* path, const void* request, size_t request_size, char* out, size_t cap) {
  if (!out || cap == 0) return -1;

  int fd = kx_unix_connect(path, request, request_size);
  if (fd == -1) return -1;

  /* The peer reads the length it was given and stops there, so this is only for
   * one that reads on: end the write side. */
  shutdown(fd, SHUT_WR);

  int64_t total = 0;
  for (;;) {
    if ((size_t)total >= cap) break;

    ssize_t n = recv(fd, out + total, cap - (size_t)total, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    if (n == 0) break;

    total += n;
  }
  close(fd);

  out[(size_t)total < cap ? (size_t)total : cap - 1] = '\0';
  return total;
}

int64_t kx_unix_reply(const char* path, const void* request, size_t request_size,
                      const void* terminator, size_t terminator_size,
                      char* out, size_t cap, uint32_t timeout_ms) {
  if (!out || cap == 0 || !terminator || terminator_size == 0) return -1;

  int fd = kx_unix_connect(path, request, request_size);
  if (fd == -1) return -1;

  /* Bounded, so a peer that accepts and then says nothing costs the caller a
   * wait instead of the daemon: without this the read would sit on a connection
   * the peer has no reason to close. */
  struct timeval timeout = {
      .tv_sec = (time_t)(timeout_ms / 1000),
      .tv_usec = (suseconds_t)((timeout_ms % 1000) * 1000),
  };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));

  const char* end = (const char*)terminator;
  int64_t total = 0;
  for (;;) {
    if ((size_t)total >= cap) break;

    ssize_t n = recv(fd, out + total, cap - (size_t)total, 0);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    if (n == 0) break;

    total += n;
    /* Every reply this is for ends with the terminator, so the read stops at the
     * end of the message rather than at the end of the connection. */
    if ((size_t)total >= terminator_size &&
        memcmp(out + total - terminator_size, end, terminator_size) == 0) {
      break;
    }
  }
  close(fd);

  out[(size_t)total < cap ? (size_t)total : cap - 1] = '\0';
  return total;
}

/* One connection to a streaming peer: connect, send the request whole, and keep
 * the descriptor open for the reads that follow. `timeout_ms` bounds each read,
 * so an event stream that goes quiet does not park the reader forever. */
int kx_unix_stream_open(const char* path, const void* request, size_t request_size,
                        uint32_t timeout_ms) {
  int fd = kx_unix_connect(path, request, request_size);
  if (fd == -1) return -1;

  struct timeval timeout = {
      .tv_sec = (time_t)(timeout_ms / 1000),
      .tv_usec = (suseconds_t)((timeout_ms % 1000) * 1000),
  };
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
  return fd;
}

/* Returns bytes read (> 0), 0 on end of stream, -2 when the read timed out
 * without data, and -1 on any other failure. */
int64_t kx_unix_stream_read(int fd, char* out, size_t cap) {
  if (fd < 0 || !out || cap == 0) return -1;
  for (;;) {
    ssize_t n = recv(fd, out, cap, 0);
    if (n > 0) return (int64_t)n;
    if (n == 0) return 0;
    if (errno == EINTR) continue;
    if (errno == EAGAIN || errno == EWOULDBLOCK) return -2;
    return -1;
  }
}

void kx_unix_stream_close(int fd) {
  if (fd >= 0) close(fd);
}


bool kx_ax_trusted(void) {
  /* The same question the engine's watchdog asks once a second. Asked here so
     that `kxdesk hotkey status` can answer it for the daemon's own code identity,
     which is the identity an Accessibility grant has to match: a grant given to an
     earlier build is a grant this process does not have. */
  return AXIsProcessTrusted();
}

bool kx_ax_request(void) {
  const void* keys[] = { (const void*)kAXTrustedCheckOptionPrompt };
  const void* values[] = { (const void*)kCFBooleanTrue };
  CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1,
                                               &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
  if (options == NULL) return AXIsProcessTrusted();

  /* The prompt is the system's own dialog and the answer to it arrives later, in
     the preferences domain - so the return value is today's grant, never the
     user's answer. */
  bool granted = AXIsProcessTrustedWithOptions(options);
  CFRelease(options);
  return granted;
}

/// Input Monitoring: the grant, on top of Accessibility, that lets key events
/// reach an event tap. TCC's own order - granted, denied, never asked - as an int
/// so the Zig side can name it.
int kx_input_monitoring(void) {
  switch (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)) {
    case kIOHIDAccessTypeGranted:
      return 0;
    case kIOHIDAccessTypeDenied:
      return 1;
    default:
      return 2;
  }
}

bool kx_request_input_monitoring(void) {
  /* The system's own dialog, blocking until it is answered - which is why the
     daemon asks from a command and never on its startup path. */
  return IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
}

bool kx_secure_input(uint32_t* pid) {
  /* While any process holds Secure Event Input, the window server withholds every
     key event from every event tap - no callback, no error - so a granted tap that
     is running still sees nothing. The session dictionary names the holder. */
  *pid = 0;
  if (!IsSecureEventInputEnabled()) return false;

  CFDictionaryRef session = CGSessionCopyCurrentDictionary();
  if (session == NULL) return true;

  CFNumberRef holder = CFDictionaryGetValue(session, CFSTR("kCGSSessionSecureInputPID"));
  if (holder != NULL) {
    int value = 0;
    if (CFNumberGetValue(holder, kCFNumberIntType, &value) && value > 0) {
      *pid = (uint32_t)value;
    }
  }
  CFRelease(session);
  return true;
}

void kx_run_loop_run(void) {
  CFRunLoopRun();
}

/* The window id behind an accessibility element: not in a public header, so it
   is resolved once from the default search order. */
typedef AXError (*kx_ax_window_id)(AXUIElementRef element, uint32_t* window_id);

static AXError kx_wm_element_window(AXUIElementRef element, uint32_t* window_id) {
  static kx_ax_window_id get_window;
  static bool looked = false;
  if (!looked) {
    looked = true;
    /* Through the default search order rather than a framework name: every
       accessibility client, this one included, reaches these through the image
       AppKit has already loaded. */
    get_window = (kx_ax_window_id)dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
  }
  if (get_window == NULL) return kAXErrorNotImplemented;
  return get_window(element, window_id);
}

/* Applications the pipe observes at once. An application past this is simply not
   observed: its window changes still arrive as full refreshes from the window
   server and the workspace. */
#define KX_WM_MAX_APPS 96

/* A slot is never moved - the accessibility observer holds its address as the
   callback's context - so a detached application leaves a hole that the next one
   fills. `name` outlives the observer, because a callback already queued still
   reads it. */
typedef struct {
  pid_t pid; /* 0 for a free slot */
  char name[64];
  AXUIElementRef element;
  AXObserverRef observer;
} kx_wm_app;

static kx_wm_handler g_wm_handler = NULL;
static kx_wm_app g_wm_apps[KX_WM_MAX_APPS];
static NSMutableArray* g_wm_workspace_tokens;
static bool g_wm_started = false;

static void kx_wm_notify(const char* kind, uint32_t window_id, const char* app_name) {
  kx_wm_handler handler = g_wm_handler;
  if (handler == NULL) return;
  handler(kind, window_id, app_name);
}

static uint32_t kx_wm_window_id(AXUIElementRef element) {
  uint32_t window_id = 0;
  if (element == NULL) return 0;
  if (kx_wm_element_window(element, &window_id) != kAXErrorSuccess) return 0;
  return window_id;
}

static void kx_wm_ax_event(AXObserverRef observer, AXUIElementRef element,
                           CFStringRef notification, void* context) {
  kx_wm_app* app = context;
  const char* name = app != NULL ? app->name : "";

  if (CFEqual(notification, kAXCreatedNotification)) {
    uint32_t window_id = kx_wm_window_id(element);
    if (window_id != 0) return kx_wm_notify("created", window_id, name);
    return kx_wm_notify("changed", 0, "");
  }
  if (CFEqual(notification, kAXTitleChangedNotification)) {
    uint32_t window_id = kx_wm_window_id(element);
    if (window_id != 0) return kx_wm_notify("title", window_id, "");
    return kx_wm_notify("changed", 0, "");
  }
  /* Destroyed included: the header says the element a destroyed notification
     carries is already stale, so it is never queried. */
  kx_wm_notify("changed", 0, "");
}

static kx_wm_app* kx_wm_slot(pid_t pid, bool reserve) {
  kx_wm_app* free_slot = NULL;
  for (size_t i = 0; i < KX_WM_MAX_APPS; i++) {
    if (g_wm_apps[i].pid == pid) return &g_wm_apps[i];
    if (free_slot == NULL && g_wm_apps[i].pid == 0) free_slot = &g_wm_apps[i];
  }
  if (!reserve || free_slot == NULL) return NULL;
  free_slot->pid = pid;
  return free_slot;
}

/* Observe one application's windows, and schedule `attempts_left` more tries when
   the application could not answer yet.

   Every notification is registered on the application element: that is where this
   macOS delivers an application's window notifications, and window elements refuse
   all of them. Observed this way a title change names its window, a created window
   names its application, and everything else is one full refresh. */
static void kx_wm_attach(pid_t pid, const char* name, uint8_t attempts_left) {
  if (pid <= 0 || pid == getpid()) return;

  kx_wm_app* slot = kx_wm_slot(pid, true);
  if (slot == NULL || slot->observer != NULL) return;

  AXObserverRef observer = NULL;
  AXUIElementRef element = NULL;
  AXError first_error = kAXErrorSuccess;
  size_t added = 0;

  if (AXObserverCreate(pid, kx_wm_ax_event, &observer) != kAXErrorSuccess) {
    observer = NULL;
  } else if ((element = AXUIElementCreateApplication(pid)) != NULL) {
    /* A wedged application must not hold the main thread, which is also the hotkey
       engine's run loop: half a second is well past a responsive application's
       answer, so a slow one costs a missed event rather than a stalled keyboard. */
    AXUIElementSetMessagingTimeout(element, 0.5f);

    CFStringRef notifications[] = {
        kAXCreatedNotification,
        kAXFocusedWindowChangedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification,
        kAXTitleChangedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXUIElementDestroyedNotification,
    };
    for (size_t i = 0; i < sizeof notifications / sizeof notifications[0]; i++) {
      AXError error = AXObserverAddNotification(observer, element, notifications[i], slot);
      if (error == kAXErrorSuccess) added++;
      else if (first_error == kAXErrorSuccess) first_error = error;
    }
  }

  if (added == 0) {
    if (element != NULL) CFRelease(element);
    if (observer != NULL) CFRelease(observer);
    slot->pid = 0;

    /* Only an application that was busy, or not there yet, is worth asking again:
       one that supports none of these notifications never will, and three more
       tries would be three timeouts on the main thread. The helper processes of a
       browser's framework are exactly that. */
    /* A block captures scalars by value but not an array, so the name the retry
       reports with is a copy of its own. */
    if (attempts_left > 0 &&
        (first_error == kAXErrorCannotComplete || first_error == kAXErrorInvalidUIElement)) {
      char* copy = strdup(name != NULL ? name : "");
      if (copy != NULL) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
                         kx_wm_attach(pid, copy, attempts_left - 1);
                         free(copy);
                       });
      }
    }
    return;
  }

  snprintf(slot->name, sizeof slot->name, "%s", name != NULL ? name : "");
  slot->element = element;
  slot->observer = observer;
  CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer),
                     kCFRunLoopCommonModes);
}

static void kx_wm_detach(pid_t pid) {
  kx_wm_app* slot = kx_wm_slot(pid, false);
  if (slot == NULL) return;

  if (slot->observer != NULL) {
    CFRunLoopSourceRef source = AXObserverGetRunLoopSource(slot->observer);
    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRunLoopSourceInvalidate(source);
    CFRelease(slot->observer);
    slot->observer = NULL;
  }
  if (slot->element != NULL) {
    CFRelease(slot->element);
    slot->element = NULL;
  }
  slot->pid = 0;
  slot->name[0] = '\0';
}

/* Report every window an application already has as created.

   A window that comes up *with* its application is not announced: the created
   notification is what an application sends when it adds a window, not a roll call,
   and a client that attached during the launch is told nothing about the window the
   application restored. Reading them is what makes an application that opens with a
   window look like one that opened a window - which is the shape the Telegram rule
   reads, and one full refresh otherwise. */
static void kx_wm_report_windows(pid_t pid, const char* name) {
  AXUIElementRef element = AXUIElementCreateApplication(pid);
  if (element == NULL) return;
  AXUIElementSetMessagingTimeout(element, 0.5f);

  CFTypeRef windows = NULL;
  if (AXUIElementCopyAttributeValue(element, kAXWindowsAttribute, &windows) == kAXErrorSuccess &&
      windows != NULL) {
    CFArrayRef list = (CFArrayRef)windows;
    for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
      uint32_t window_id = kx_wm_window_id((AXUIElementRef)CFArrayGetValueAtIndex(list, i));
      if (window_id != 0) kx_wm_notify("created", window_id, name);
    }
    CFRelease(windows);
  }
  CFRelease(element);
}

/* An application's name for the filter the Telegram rule uses, and -0- for one the
   workspace will not name. */
static const char* kx_wm_application_name(NSRunningApplication* application) {
  NSString* name = application.localizedName;
  return name != nil ? name.UTF8String : "";
}

/* The workspace's own notifications: launches and terminates drive the observers,
   and the rest are full refreshes. The display notification is spelled as a string
   because it is not in the SDK headers. */
static void kx_wm_observe_workspace(void) {
  NSNotificationCenter* center = [[NSWorkspace sharedWorkspace] notificationCenter];
  NSMutableArray* tokens = [NSMutableArray array];
  NSOperationQueue* main_queue = [NSOperationQueue mainQueue];

  void (^refresh)(NSNotification*) = ^(NSNotification* note) {
    kx_wm_notify("changed", 0, "");
  };

  [tokens addObject:[center addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                                       object:nil
                                        queue:main_queue
                                   usingBlock:^(NSNotification* note) {
                                     NSRunningApplication* app =
                                         note.userInfo[NSWorkspaceApplicationKey];
                                     if (app == nil) return;
                                     kx_wm_attach(app.processIdentifier,
                                                  kx_wm_application_name(app), 3);
                                     kx_wm_report_windows(app.processIdentifier,
                                                          kx_wm_application_name(app));
                                   }]];
  [tokens addObject:[center addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                                       object:nil
                                        queue:main_queue
                                   usingBlock:^(NSNotification* note) {
                                     NSRunningApplication* app =
                                         note.userInfo[NSWorkspaceApplicationKey];
                                     if (app != nil) kx_wm_detach(app.processIdentifier);
                                   }]];
  /* Also the second chance for an application that refused to be observed when the
     pipe started: coming to the front is when its windows matter. */
  [tokens addObject:[center addObserverForName:NSWorkspaceDidActivateApplicationNotification
                                       object:nil
                                        queue:main_queue
                                   usingBlock:^(NSNotification* note) {
                                     NSRunningApplication* app =
                                         note.userInfo[NSWorkspaceApplicationKey];
                                     if (app != nil) {
                                       kx_wm_attach(app.processIdentifier,
                                                    kx_wm_application_name(app), 0);
                                     }
                                     refresh(note);
                                   }]];

  NSArray* changes = @[
    NSWorkspaceDidHideApplicationNotification,
    NSWorkspaceDidUnhideApplicationNotification,
    NSWorkspaceActiveSpaceDidChangeNotification,
    NSWorkspaceDidWakeNotification,
    @"NSWorkspaceActiveDisplayDidChangeNotification",
  ];
  for (NSString* name in changes) {
    [tokens addObject:[center addObserverForName:name
                                         object:nil
                                          queue:main_queue
                                     usingBlock:refresh]];
  }

  g_wm_workspace_tokens = tokens;
}

bool kx_wm_events_start(kx_wm_handler handler) {
  if (handler == NULL) return false;
  if (g_wm_started) return g_wm_handler == handler;
  g_wm_started = true;
  g_wm_handler = handler;

  /* Everything is registered on the main run loop and nowhere else: the
     accessibility sources and the workspace's main-queue delivery are both serviced
     by that one loop, and a registration made from a thread that never runs one
     would never deliver. */
  CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
    for (NSRunningApplication* app in [[NSWorkspace sharedWorkspace] runningApplications]) {
      kx_wm_attach(app.processIdentifier, kx_wm_application_name(app), 3);
    }
    kx_wm_observe_workspace();

  });
  CFRunLoopWakeUp(CFRunLoopGetMain());
  return true;
}

bool kx_browser_open(void) {
  @autoreleasepool {
    NSWorkspace* workspace = [NSWorkspace sharedWorkspace];

    /* Asking the workspace which application handles an `https` URL is the
     * system's own answer to "the default browser", and it follows a change the
     * user makes in System Settings without anything here being reconfigured. */
    NSURL* probe = [NSURL URLWithString:@"https://example.com"];
    NSURL* application_url = probe ? [workspace URLForApplicationToOpenURL:probe] : nil;
    NSString* identifier =
        application_url ? [NSBundle bundleWithURL:application_url].bundleIdentifier : nil;
    NSRunningApplication* target =
        identifier ? [NSRunningApplication runningApplicationsWithBundleIdentifier:identifier].firstObject
                   : nil;

    /* No default could be read: fall back to the browser this machine uses,
     * by the bundle it ships under rather than by its display name. */
    if (!application_url) {
      application_url = [NSURL fileURLWithPath:@"/Applications/Zen.app"];
      target = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"app.zen-browser.zen"]
                   .firstObject;
    }

    /* A summon, not a toggle: an application already in front is left exactly
     * as it is, and one behind something else is raised. */
    if (target && target.processIdentifier == workspace.frontmostApplication.processIdentifier) {
      return true;
    }

    if (!application_url) return false;

    /* The raise is handed to the workspace instead of asked of the running
     * application: `activateWithOptions:` blocks this thread for a second on the
     * activation handshake - a launchd agent has no window-server connection to
     * activate from - while the workspace's launch-services client brings the
     * application forward in the time `open -a` takes, and returns at once. The
     * request is asynchronous either way: the caller has nothing to wait for. */
    NSWorkspaceOpenConfiguration* configuration = [NSWorkspaceOpenConfiguration configuration];
    [workspace openApplicationAtURL:application_url
                      configuration:configuration
                  completionHandler:nil];
    return true;
  }
}

/// Step the keyboard's backlight, one illumination key press per step.
///
/// There is no public API for this, and the keyboard has no keys for it either, so
/// the post is the system's own path: the illumination media key moves the backlight
/// a sixteenth and shows the HUD, and the system's auto-brightness rule keeps
/// applying. `CoreBrightness`'s `KeyboardBrightnessClient` could set a level, but it
/// would skip the HUD and that rule. The marker is the engine's: an action a binding
/// posted is not a user press, and its tap skips its own events.
bool kx_backlight_step(int32_t steps) {
  /* `!skhd`: the event marker the engine in `src/hotkey.zig` checks. */
  const long long engine_marker = 0x736B6864;

  @autoreleasepool {
    if (steps == 0) return true;

    const unsigned short key =
        steps > 0 ? NX_KEYTYPE_ILLUMINATION_UP : NX_KEYTYPE_ILLUMINATION_DOWN;
    const int32_t presses = steps > 0 ? steps : -steps;

    for (int32_t i = 0; i < presses; i++) {
      for (int down = 1; down >= 0; down--) {
        NSEvent* event =
            [NSEvent otherEventWithType:NSEventTypeSystemDefined
                               location:NSZeroPoint
                          modifierFlags:0
                              timestamp:0
                           windowNumber:0
                                context:nil
                                subtype:NX_SUBTYPE_AUX_CONTROL_BUTTONS
                                  data1:((long)key << 16) | (down ? 0x0a00 : 0x0b00)
                                  data2:-1];
        if (event == nil) return false;

        CGEventRef cg_event = [event CGEvent];
        if (cg_event == NULL) return false;
        CGEventSetIntegerValueField(cg_event, kCGEventSourceUserData, engine_marker);
        CGEventPost(kCGHIDEventTap, cg_event);
      }
    }
  }

  return true;
}

bool kx_clipboard_set(const char* text) {
  if (!text) return false;

  /* The caller is a thread of its own that outlives this call many times over,
   * so the objects created here are released into a pool of their own rather
   * than into the thread's, which would only drain when the thread ends. */
  @autoreleasepool {
    NSPasteboard* pasteboard = [NSPasteboard generalPasteboard];
    if (!pasteboard) return false;

    NSString* string = [NSString stringWithUTF8String:text];
    if (!string) return false;

    [pasteboard clearContents];
    return [pasteboard setString:string forType:NSPasteboardTypeString];
  }
}

bool kx_display_name_at(size_t index, char* out, size_t cap) {
  @autoreleasepool {
    NSArray<NSScreen*>* screens = [NSScreen screens];
    if (index >= screens.count) return false;

    const char* name = screens[index].localizedName.UTF8String;
    if (!name) return false;
    const size_t length = strlen(name);
    if (length + 1 > cap) return false;
    memcpy(out, name, length + 1);
    return true;
  }
}

bool kx_display_id_by_name(const char* name, uint32_t* out) {
  if (!name || !out) return false;
  @autoreleasepool {
    for (NSScreen* screen in [NSScreen screens]) {
      const char* candidate = screen.localizedName.UTF8String;
      if (!candidate || strcmp(candidate, name) != 0) continue;
      NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
      *out = number.unsignedIntValue;
      return true;
    }
    return false;
  }
}

bool kx_has_onscreen_window(int32_t pid) {
  @autoreleasepool {
    /* On screen only, which is the whole question: a window hidden the way
     * kitty hides a panel is one the window server no longer returns here. */
    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!windows) return false;

    bool found = false;
    const CFIndex count = CFArrayGetCount(windows);
    for (CFIndex index = 0; index < count; index++) {
      NSDictionary* window = (__bridge NSDictionary*)CFArrayGetValueAtIndex(windows, index);
      NSNumber* owner = window[(id)kCGWindowOwnerPID];
      if (owner.intValue != pid) continue;
      found = true;
      break;
    }

    CFRelease(windows);
    return found;
  }
}

/* ---- display of a panel's window --------------------------------------- */

/* A panel's `output_name` is matched against the monitors its process saw at
 * start-up, and a name that is not in that list is accepted and then ignored.
 * What actually happened is therefore only visible from the window server. */

/// The display whose screen holds this rectangle's centre, in the coordinates
/// `NSScreen` frames are in: `CGWindowList`' y runs down from the main display's
/// top-left edge, `NSScreen`' runs up from its bottom-left one.
static int64_t kx_display_of(CGRect bounds, double main_height) {
  const double x = CGRectGetMidX(bounds);
  const double y = main_height - CGRectGetMidY(bounds);

  for (NSScreen* screen in [NSScreen screens]) {
    const CGRect frame = screen.frame;
    if (x < CGRectGetMinX(frame) || x >= CGRectGetMaxX(frame)) continue;
    if (y < CGRectGetMinY(frame) || y >= CGRectGetMaxY(frame)) continue;
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
  }
  return -1;
}

/// The largest window of `pid` in an already fetched list, or nil when the process
/// has none with an area: a quick access terminal's window is the big one, and its
/// helpers are small or empty.
static NSDictionary* kx_largest_window(CFArrayRef windows, int32_t pid) {
  NSDictionary* largest = nil;
  double best = 0;
  const CFIndex count = CFArrayGetCount(windows);
  for (CFIndex index = 0; index < count; index++) {
    NSDictionary* window = (__bridge NSDictionary*)CFArrayGetValueAtIndex(windows, index);
    if ([window[(id)kCGWindowOwnerPID] intValue] != pid) continue;

    CGRect bounds = CGRectZero;
    CGRectMakeWithDictionaryRepresentation(
        (__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &bounds);
    const double area = bounds.size.width * bounds.size.height;
    if (area <= best) continue;
    best = area;
    largest = window;
  }
  return largest;
}

int32_t kx_panel_display(int32_t pid) {
  @autoreleasepool {
    NSArray<NSScreen*>* screens = [NSScreen screens];
    const double main_height = screens.count > 0 ? screens[0].frame.size.height : 0;

    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionAll | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!windows) return -1;

    NSDictionary* window = kx_largest_window(windows, pid);
    CGRect bounds = CGRectZero;
    if (window) {
      CGRectMakeWithDictionaryRepresentation(
          (__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &bounds);
    }
    CFRelease(windows);

    if (!window) return -1;
    return (int32_t)kx_display_of(bounds, main_height);
  }
}

/* ---- blackout overlay ------------------------------------------------- */

/* One helper process owns the overlay: `wm blackout` starts it, a second press
 * connects to its socket to stop it, and it ends by itself when focus leaves the
 * application it was started in. There is no second caller and no other thread,
 * so the state is file-scope. */

static int g_blackout_listener = -1;
static char g_blackout_socket[sizeof(((struct sockaddr_un*)0)->sun_path)];
static NSMutableArray<NSWindow*>* g_blackout_windows = nil;
static pid_t g_blackout_application = 0;

static void kx_blackout_teardown(void) {
  for (NSWindow* window in g_blackout_windows) [window orderOut:nil];
  g_blackout_windows = nil;
  if (g_blackout_listener >= 0) {
    close(g_blackout_listener);
    g_blackout_listener = -1;
  }
  if (g_blackout_socket[0] != '\0') {
    unlink(g_blackout_socket);
    g_blackout_socket[0] = '\0';
  }
}

static void kx_blackout_end(void) {
  kx_blackout_teardown();
  exit(0);
}

static int kx_blackout_connect(const char* path) {
  if (!path || path[0] == '\0' || strlen(path) >= sizeof(g_blackout_socket)) return -1;

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd < 0) return -1;

  struct sockaddr_un address;
  memset(&address, 0, sizeof(address));
  address.sun_family = AF_UNIX;
  strcpy(address.sun_path, path);

  if (connect(fd, (struct sockaddr*)&address, sizeof(address)) != 0) {
    close(fd);
    return -1;
  }
  return fd;
}

bool kx_blackout_stop(const char* socket_path) {
  int fd = kx_blackout_connect(socket_path);
  if (fd < 0) return false;
  close(fd);
  return true;
}

bool kx_blackout_run(uint32_t display_id, const char* socket_path) {
  @autoreleasepool {
    if (!socket_path || socket_path[0] == '\0' ||
        strlen(socket_path) >= sizeof(g_blackout_socket)) {
      return false;
    }

    /* The caller checks for a running overlay first. Checking again here closes
     * the gap before this process has a socket of its own: a press that raced
     * with the previous helper still turns the previous one off instead of
     * drawing a second overlay. */
    if (kx_blackout_stop(socket_path)) return true;

    unlink(socket_path);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listener < 0) return false;

    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strcpy(address.sun_path, socket_path);
    if (bind(listener, (struct sockaddr*)&address, sizeof(address)) != 0 ||
        listen(listener, 1) != 0) {
      close(listener);
      unlink(socket_path);
      return false;
    }

    g_blackout_listener = listener;
    strcpy(g_blackout_socket, socket_path);

    NSWorkspace* workspace = [NSWorkspace sharedWorkspace];
    g_blackout_application = workspace.frontmostApplication.processIdentifier;

    /* An accessory application may draw windows but never takes the keyboard;
     * the overlay itself is borderless and ignores the pointer, so the display
     * under it keeps behaving as it did. */
    NSApplication* application = [NSApplication sharedApplication];
    [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [application finishLaunching];

    g_blackout_windows = [NSMutableArray array];
    bool matched = false;
    for (NSScreen* screen in [NSScreen screens]) {
      NSNumber* number = screen.deviceDescription[@"NSScreenNumber"];
      if (number.unsignedIntValue == display_id) {
        matched = true;
        continue;
      }

      NSWindow* window = [[NSWindow alloc] initWithContentRect:screen.frame
                                                     styleMask:NSWindowStyleMaskBorderless
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
      window.backgroundColor = [NSColor blackColor];
      window.opaque = YES;
      window.hasShadow = NO;
      window.ignoresMouseEvents = YES;
      /* Above the menu bar, the Dock and a native-fullscreen window, and present
       * on every Space including the fullscreen ones. */
      window.level = NSScreenSaverWindowLevel;
      window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorStationary |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorIgnoresCycle;
      [window orderFrontRegardless];
      [g_blackout_windows addObject:window];
    }

    if (!matched) {
      kx_blackout_teardown();
      return false;
    }

    /* A connection is the stop signal: the second press connects and closes,
     * and there is no message to parse. */
    dispatch_source_t source = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_READ, (uintptr_t)g_blackout_listener, 0,
        dispatch_get_main_queue());
    dispatch_source_set_event_handler(source, ^{
      int client = accept(g_blackout_listener, NULL, NULL);
      if (client >= 0) close(client);
      kx_blackout_end();
    });
    dispatch_resume(source);

    NSNotificationCenter* center = workspace.notificationCenter;

    /* Focus moving to another application is the end of the mode. */
    [center addObserverForName:NSWorkspaceDidActivateApplicationNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification* note) {
                      NSRunningApplication* changed = note.userInfo[NSWorkspaceApplicationKey];
                      if (!changed) return;
                      pid_t pid = changed.processIdentifier;
                      if (pid == getpid() || pid == g_blackout_application) return;
                      kx_blackout_end();
                    }];

    /* An application that quits need not activate another one first - a last
     * window closing is enough - so its termination ends the mode too. */
    [center addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification* note) {
                      NSRunningApplication* changed = note.userInfo[NSWorkspaceApplicationKey];
                      if (changed && changed.processIdentifier == g_blackout_application) {
                        kx_blackout_end();
                      }
                    }];

    /* The notification center only reports changes from this point on, so a
     * focus change during setup is caught by reading the state once more. The
     * helper itself never counts as a change. */
    NSRunningApplication* frontmost = workspace.frontmostApplication;
    if (frontmost.processIdentifier != getpid() &&
        frontmost.processIdentifier != g_blackout_application) {
      kx_blackout_end();
    }

    [application run];
    kx_blackout_teardown();
    return true;
  }
}

/* =========================================================================
 * The privacy guide: the panel that walks one drag into the Input Monitoring
 * list.
 *
 * TCC grants Input Monitoring to a code identity, and only the process that
 * wants to seize can ask for its own. So nothing here can query the grabber's
 * grant - the panel is told, by a socket probe the caller hands in, whether the
 * drag has landed yet.
 *
 * `anomalyco/hex`'s `native/permission_guide.m` is where this shape comes from:
 * a non-activating panel parked in the corner of the System Settings window, a
 * tile that begins a real dragging session for the bundle's URL, and a timer that
 * follows the window rather than assuming it stays where it was opened.
 * ====================================================================== */

typedef bool (*kx_guide_done)(void);

static NSPanel* g_guide_panel;
static NSTimer* g_guide_follow;
static dispatch_source_t g_guide_watch;
static _Atomic bool g_guide_granted;
static bool g_guide_closed_by_grant;
static NSString* g_guide_script;
static NSUInteger g_guide_requests;

static NSString* const kx_settings_bundle = @"com.apple.systempreferences";

/* The tile: what System Settings will list, and the source of the drag. */
@interface KxGuideTile : NSView <NSDraggingSource>
@property(nonatomic, strong) NSURL* bundle;
@property(nonatomic, strong) NSImage* icon;
@property(nonatomic, copy) NSString* name;
@property(nonatomic, strong) NSEvent* pressed;
@end

@implementation KxGuideTile

- (BOOL)acceptsFirstMouse:(NSEvent*)event {
  return YES;
}

- (void)resetCursorRects {
  [self addCursorRect:self.bounds cursor:NSCursor.openHandCursor];
}

- (void)drawRect:(NSRect)dirty {
  NSBezierPath* background =
      [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:8 yRadius:8];
  [[NSColor colorWithWhite:0.5 alpha:0.12] setFill];
  [background fill];
  [self.icon drawInRect:NSMakeRect(10, 6, 32, 32)];
  [self.name drawAtPoint:NSMakePoint(52, 14)
          withAttributes:@{
            NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName : NSColor.labelColor,
          }];
}

- (void)mouseDown:(NSEvent*)event {
  self.pressed = event;
}

- (void)mouseDragged:(NSEvent*)event {
  if (self.pressed == nil) return;
  CGFloat dx = event.locationInWindow.x - self.pressed.locationInWindow.x;
  CGFloat dy = event.locationInWindow.y - self.pressed.locationInWindow.y;
  if (hypot(dx, dy) < 3) return;

  NSDraggingItem* item = [[NSDraggingItem alloc] initWithPasteboardWriter:self.bundle];
  NSBitmapImageRep* representation = [self bitmapImageRepForCachingDisplayInRect:self.bounds];
  [self cacheDisplayInRect:self.bounds toBitmapImageRep:representation];
  NSImage* snapshot = [[NSImage alloc] initWithSize:self.bounds.size];
  [snapshot addRepresentation:representation];
  [item setDraggingFrame:self.bounds contents:snapshot];

  NSDraggingSession* session = [self beginDraggingSessionWithItems:@[ item ]
                                                             event:self.pressed
                                                            source:self];
  session.animatesToStartingPositionsOnCancelOrFail = YES;
  session.draggingFormation = NSDraggingFormationNone;
  self.pressed = nil;
}

- (NSDragOperation)draggingSession:(NSDraggingSession*)session
    sourceOperationMaskForDraggingContext:(NSDraggingContext)context {
  return NSDragOperationCopy;
}

@end

@interface KxGuideAction : NSObject
- (void)install:(id)sender;
- (void)close:(id)sender;
@end

static void kx_guide_end(bool granted);

@implementation KxGuideAction

- (void)install:(id)sender {
  if (g_guide_script != nil) {
    /* Terminal opened on the script, not `osascript`: a `.command` needs no
     * Automation grant and hands the user a real terminal, which is what the
     * password prompt inside it wants. */
    [NSTask launchedTaskWithLaunchPath:@"/usr/bin/open"
                             arguments:@[ @"-a", @"Terminal", g_guide_script ]];
  }
  kx_guide_end(false);
}

- (void)close:(id)sender {
  kx_guide_end(false);
}

@end

static bool kx_guide_settings_open(void) {
  NSArray<NSRunningApplication*>* apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:kx_settings_bundle];
  if (apps.count == 0) return NO;

  pid_t pid = apps.firstObject.processIdentifier;
  NSArray* windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  for (NSDictionary* window in windows) {
    if ([window[(id)kCGWindowOwnerPID] intValue] == pid &&
        [window[(id)kCGWindowLayer] integerValue] == 0) {
      return YES;
    }
  }
  return NO;
}

/* System Settings that is not running yet drops the pane in the URL while it
 * restores the pane it showed last, so after a cold launch the URL goes again
 * once its window is up and settled. */
static void kx_guide_open_pane(NSURL* url) {
  BOOL cold = [NSRunningApplication runningApplicationsWithBundleIdentifier:kx_settings_bundle]
                  .count == 0;
  NSUInteger request = ++g_guide_requests;
  [[NSWorkspace sharedWorkspace] openURL:url];
  if (!cold) return;

  __block NSUInteger polls = 0;
  [NSTimer scheduledTimerWithTimeInterval:0.1
                                  repeats:YES
                                    block:^(NSTimer* timer) {
                                      polls += 1;
                                      if (request != g_guide_requests || polls > 100) {
                                        [timer invalidate];
                                        return;
                                      }
                                      if (!kx_guide_settings_open()) return;
                                      [timer invalidate];
                                      for (NSNumber* delay in @[ @0.35, @1.2 ]) {
                                        dispatch_after(
                                            dispatch_time(DISPATCH_TIME_NOW,
                                                          (int64_t)(delay.doubleValue *
                                                                    NSEC_PER_SEC)),
                                            dispatch_get_main_queue(), ^{
                                              if (request == g_guide_requests) {
                                                [[NSWorkspace sharedWorkspace] openURL:url];
                                              }
                                            });
                                      }
                                    }];
}

/* The Settings window in the window server's coordinates, largest window first:
 * a pane's sheet is a window too. */
static CGRect kx_guide_settings_frame(void) {
  NSArray<NSRunningApplication*>* apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:kx_settings_bundle];
  if (apps.count == 0) return CGRectNull;
  pid_t pid = apps.firstObject.processIdentifier;

  NSArray* windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  CGRect best = CGRectNull;
  for (NSDictionary* window in windows) {
    if ([window[(id)kCGWindowOwnerPID] intValue] != pid) continue;
    if ([window[(id)kCGWindowLayer] integerValue] != 0) continue;
    CGRect frame;
    if (!CGRectMakeWithDictionaryRepresentation(
            (__bridge CFDictionaryRef)window[(id)kCGWindowBounds], &frame)) {
      continue;
    }
    if (frame.size.width < 300 || frame.size.height < 200) continue;
    if (CGRectIsNull(best) ||
        frame.size.width * frame.size.height > best.size.width * best.size.height) {
      best = frame;
    }
  }
  return best;
}

/* The window server counts y down from the top of the primary display; AppKit
 * counts it up from the bottom of it. */
static NSRect kx_guide_appkit_frame(CGRect frame) {
  NSScreen* primary = NSScreen.screens.firstObject;
  if (primary == nil) return NSRectFromCGRect(frame);
  return NSMakeRect(frame.origin.x,
                    primary.frame.size.height - frame.origin.y - frame.size.height,
                    frame.size.width, frame.size.height);
}

static void kx_guide_follow_settings(void) {
  if (g_guide_granted) {
    kx_guide_end(true);
    return;
  }
  CGRect quartz = kx_guide_settings_frame();
  if (CGRectIsNull(quartz)) return;

  NSRect settings = kx_guide_appkit_frame(quartz);
  NSSize size = g_guide_panel.frame.size;
  NSScreen* screen = nil;
  for (NSScreen* candidate in NSScreen.screens) {
    if (NSIntersectsRect(candidate.frame, settings)) {
      screen = candidate;
      break;
    }
  }
  if (screen == nil) screen = NSScreen.mainScreen;
  NSRect visible = screen != nil ? screen.visibleFrame : settings;

  CGFloat x = NSMaxX(settings) - size.width - 16;
  CGFloat y = NSMinY(settings) + 16;
  x = MIN(MAX(x, NSMinX(visible) + 8), NSMaxX(visible) - size.width - 8);
  y = MIN(MAX(y, NSMinY(visible) + 8), NSMaxY(visible) - size.height - 8);
  [g_guide_panel setFrameOrigin:NSMakePoint(x, y)];
  [g_guide_panel orderFrontRegardless];
}

static void kx_guide_end(bool granted) {
  if (granted) g_guide_closed_by_grant = true;
  if (g_guide_follow != nil) {
    [g_guide_follow invalidate];
    g_guide_follow = nil;
  }
  if (g_guide_watch != nil) {
    dispatch_source_cancel(g_guide_watch);
    g_guide_watch = nil;
  }
  [g_guide_panel orderOut:nil];
  [NSApp stop:nil];
  /* `stop` only takes effect when the run loop next turns, and a panel waiting
   * for a drag has no events of its own to turn it. */
  NSEvent* wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                     location:NSZeroPoint
                                modifierFlags:0
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:0
                                        data1:0
                                        data2:0];
  [NSApp postEvent:wake atStart:YES];
}

bool kx_guide_run(const char* bundle_path, const char* instruction, const char* pane_url,
                  const char* install_script, bool (*done)(void)) {
  @autoreleasepool {
    if (instruction == NULL || pane_url == NULL) return false;

    g_guide_granted = false;
    g_guide_closed_by_grant = false;
    g_guide_script = install_script != NULL ? [NSString stringWithUTF8String:install_script] : nil;

    NSApplication* application = [NSApplication sharedApplication];
    /* An accessory may draw windows in front of another application and never
     * activates: the panel must not take the keyboard away from the System
     * Settings list the user is about to drag into. */
    [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [application finishLaunching];

    NSURL* pane = [NSURL URLWithString:[NSString stringWithUTF8String:pane_url]];
    if (pane != nil) kx_guide_open_pane(pane);

    bool draggable = bundle_path != NULL && bundle_path[0] != '\0';
    NSSize size = NSMakeSize(480, draggable ? 116 : 92);

    NSPanel* panel = [[NSPanel alloc]
        initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                  styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.floatingPanel = YES;
    panel.level = NSFloatingWindowLevel;
    panel.collectionBehavior =
        NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    g_guide_panel = panel;

    NSView* content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    content.wantsLayer = YES;
    content.layer.backgroundColor = NSColor.controlBackgroundColor.CGColor;
    content.layer.cornerRadius = 20;
    content.layer.borderWidth = 1;
    content.layer.borderColor = [NSColor colorWithWhite:0 alpha:0.10].CGColor;

    NSString* text = [NSString stringWithUTF8String:instruction];
    NSTextField* line = [NSTextField labelWithString:text];
    line.frame = NSMakeRect(18, draggable ? 73 : 49, size.width - 96, 24);
    line.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    line.textColor = NSColor.labelColor;
    [content addSubview:line];

    KxGuideAction* actions = [[KxGuideAction alloc] init];

    NSButton* close = [NSButton buttonWithTitle:@"Close"
                                         target:actions
                                         action:@selector(close:)];
    close.frame = NSMakeRect(size.width - 74, size.height - 32, 56, 20);
    close.bordered = NO;
    close.font = [NSFont systemFontOfSize:12];
    close.contentTintColor = NSColor.secondaryLabelColor;
    [content addSubview:close];

    if (draggable) {
      NSURL* bundle = [NSURL fileURLWithPath:[NSString stringWithUTF8String:bundle_path]];
      KxGuideTile* tile =
          [[KxGuideTile alloc] initWithFrame:NSMakeRect(18, 16, size.width - 36, 44)];
      tile.bundle = bundle;
      tile.icon = [[NSWorkspace sharedWorkspace] iconForFile:bundle.path];
      tile.icon.size = NSMakeSize(32, 32);
      tile.name = bundle.URLByDeletingPathExtension.lastPathComponent;
      [content addSubview:tile];
    } else if (g_guide_script != nil) {
      NSButton* install = [NSButton buttonWithTitle:@"Install…"
                                             target:actions
                                             action:@selector(install:)];
      install.frame = NSMakeRect(18, 12, 110, 28);
      install.bezelStyle = NSBezelStyleRounded;
      install.controlSize = NSControlSizeSmall;
      [content addSubview:install];
    }

    panel.contentView = content;

    /* The grant, polled from a thread of its own: each probe is a socket round
     * trip, and the main thread is busy following the Settings window. */
    if (done != NULL) {
      g_guide_watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                             dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
      dispatch_source_set_timer(g_guide_watch, dispatch_time(DISPATCH_TIME_NOW, 0),
                                500ull * NSEC_PER_MSEC, 200ull * NSEC_PER_MSEC);
      dispatch_source_set_event_handler(g_guide_watch, ^{
        if (done()) g_guide_granted = true;
      });
      dispatch_resume(g_guide_watch);
    }

    g_guide_follow = [NSTimer scheduledTimerWithTimeInterval:0.12
                                                     repeats:YES
                                                       block:^(NSTimer* timer) {
                                                         kx_guide_follow_settings();
                                                       }];
    kx_guide_follow_settings();

    [application run];

    if (g_guide_follow != nil) {
      [g_guide_follow invalidate];
      g_guide_follow = nil;
    }
    if (g_guide_watch != nil) {
      dispatch_source_cancel(g_guide_watch);
      g_guide_watch = nil;
    }
    [g_guide_panel orderOut:nil];
    g_guide_panel = nil;
    g_guide_script = nil;
    return g_guide_closed_by_grant;
  }
}
