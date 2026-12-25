// Platform layer for kxdesk: the small C/Objective-C seam used by the local
// shadow helper and server-mode commands.

#include <CoreFoundation/CoreFoundation.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "platform.h"

extern char** environ;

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

static int kx_unix_connect(const char* path, const void* request, size_t request_size) {
  if (!path || !request) return -1;

  struct sockaddr_un address;
  memset(&address, 0, sizeof(address));
  address.sun_family = AF_UNIX;
  if (strlen(path) >= sizeof(address.sun_path)) return -1;
  strcpy(address.sun_path, path);

  int fd = socket(AF_UNIX, SOCK_STREAM, 0);
  if (fd == -1) return -1;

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

int64_t kx_socket_message(const char* path, const void* request, size_t request_size,
                          char* out, size_t cap) {
  if (!out || cap == 0) return -1;

  int fd = kx_unix_connect(path, request, request_size);
  if (fd == -1) return -1;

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
