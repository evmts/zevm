/*
 * zevm-cow-host: runs one ZEVM execution node in a single-threaded process
 * that can fork(2) itself. Every fork is a complete live chain that shares
 * unmodified pages with its parent (copy-on-write).
 *
 * It loads the shipped `zevm.node` addon unchanged through its C ABI
 * (include/zevm.h). The addon imports napi_* symbols that only node provides;
 * NAPI_STUBS below satisfies the dynamic linker and aborts if one is called.
 *
 * Usage: ZEVM_COW_SOCKET=<abstract name> ZEVM_COW_TOKEN=<hex> \
 *        zevm-cow-host <zevm.node> <config json>
 *
 * Frames in both directions: u32 LE payload length, u8 type, payload.
 *   client -> host  'R' u32 LE deadline_ms (0 = none) + JSON-RPC text
 *                   'B' token for the new branch
 *   host -> client  'H' u32 LE pid + token   first frame of every connection
 *                   'r' response text   'n' notification, no response
 *                   'b' u32 LE child pid     'e' error text
 *                   'd' deadline hit, this process is exiting
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define NAPI_STUBS(X)                                                          \
  X(napi_check_object_type_tag) X(napi_create_async_work)                      \
  X(napi_create_bigint_uint64) X(napi_create_buffer_copy)                      \
  X(napi_create_error) X(napi_create_external) X(napi_create_function)         \
  X(napi_create_int32) X(napi_create_promise) X(napi_create_reference)         \
  X(napi_create_string_utf8) X(napi_create_uint32)                             \
  X(napi_define_properties) X(napi_delete_async_work)                          \
  X(napi_delete_reference) X(napi_get_and_clear_last_exception)                \
  X(napi_get_buffer_info) X(napi_get_cb_info) X(napi_get_null)                 \
  X(napi_get_undefined) X(napi_get_value_bigint_uint64)                        \
  X(napi_get_value_double) X(napi_get_value_external)                          \
  X(napi_get_value_int32) X(napi_get_value_string_utf8)                        \
  X(napi_get_value_uint32) X(napi_is_exception_pending)                        \
  X(napi_queue_async_work) X(napi_reject_deferred)                             \
  X(napi_resolve_deferred) X(napi_set_named_property) X(napi_throw)            \
  X(napi_throw_error) X(napi_throw_type_error) X(napi_type_tag_object)         \
  X(napi_typeof)
#define DEFINE_STUB(name)                                                      \
  __attribute__((visibility("default"))) void name(void);                      \
  void name(void) { abort(); }
NAPI_STUBS(DEFINE_STUB)

#define MAX_FRAME (256u << 20)
#define HEARTBEAT_MS 500
#define TOKEN_MAX 64

typedef struct ZevmNode ZevmNode;
typedef ZevmNode *(*create_fn)(const char *);
typedef int (*rpc_fn)(ZevmNode *, const char *, size_t, unsigned char **, size_t *);
typedef void (*free_fn)(unsigned char *, size_t);

static int sock = -1;
static char socket_name[96];
static volatile sig_atomic_t deadline_armed;
static struct timespec deadline_at;

static void fatal(const char *what, const char *detail) {
  fprintf(stderr, "zevm-cow-host: %s: %s\n", what, detail ? detail : "");
  exit(70);
}

static void put_u32(unsigned char *p, uint32_t v) {
  for (int i = 0; i < 4; i++) p[i] = (unsigned char)(v >> (8 * i));
}
static uint32_t get_u32(const unsigned char *p) {
  return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void write_all(const void *data, size_t len) {
  const unsigned char *p = data;
  while (len > 0) {
    ssize_t n = send(sock, p, len, MSG_NOSIGNAL);
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) _exit(0); /* client is gone, so is the reason to exist */
    p += n;
    len -= (size_t)n;
  }
}

/* Returns 0 on a clean EOF at a frame boundary. */
static int read_all(void *data, size_t len, int eof_ok) {
  unsigned char *p = data;
  size_t got = 0;
  while (got < len) {
    ssize_t n = read(sock, p + got, len - got);
    if (n < 0 && errno == EINTR) continue;
    if (n == 0 && got == 0 && eof_ok) return 0;
    if (n <= 0) _exit(0);
    got += (size_t)n;
  }
  return 1;
}

static void send_frame(char type, const void *a, size_t alen, const void *b, size_t blen) {
  unsigned char head[5];
  put_u32(head, (uint32_t)(alen + blen));
  head[4] = (unsigned char)type;
  write_all(head, sizeof head);
  if (alen) write_all(a, alen);
  if (blen) write_all(b, blen);
}
static void send_error(const char *text) { send_frame('e', text, strlen(text), NULL, 0); }

/*
 * Runs only while an RPC executes. Enforces the deadline from inside the
 * process, so it works while the client's event loop is blocked, and stops a
 * runaway EVM whose client died. Uses async-signal-safe calls only; no frame
 * is ever half-written here because the timer is disarmed before any write.
 */
static void on_timer(int sig) {
  (void)sig;
  int saved = errno;
  if (deadline_armed) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (now.tv_sec > deadline_at.tv_sec ||
        (now.tv_sec == deadline_at.tv_sec && now.tv_nsec >= deadline_at.tv_nsec)) {
      static const unsigned char frame[5] = {0, 0, 0, 0, 'd'};
      ssize_t ignored = send(sock, frame, sizeof frame, MSG_NOSIGNAL | MSG_DONTWAIT);
      (void)ignored;
      _exit(3);
    }
  }
  struct pollfd p = {.fd = sock, .events = POLLRDHUP};
  if (poll(&p, 1, 0) > 0 && (p.revents & (POLLHUP | POLLRDHUP | POLLERR))) _exit(0);
  errno = saved;
}

static void arm(uint32_t deadline_ms) {
  uint32_t first = HEARTBEAT_MS;
  deadline_armed = 0;
  if (deadline_ms) {
    clock_gettime(CLOCK_MONOTONIC, &deadline_at);
    deadline_at.tv_sec += deadline_ms / 1000;
    deadline_at.tv_nsec += (long)(deadline_ms % 1000) * 1000000L;
    if (deadline_at.tv_nsec >= 1000000000L) deadline_at.tv_sec++, deadline_at.tv_nsec -= 1000000000L;
    deadline_armed = 1;
    if (deadline_ms < first) first = deadline_ms;
  }
  /* Short deadlines re-check every 5 ms once due; long ones every heartbeat. */
  long every = deadline_ms && deadline_ms < HEARTBEAT_MS ? 5000 : 50000;
  struct itimerval t = {{0, every}, {0, 0}};
  t.it_value.tv_sec = first / 1000;
  t.it_value.tv_usec = (suseconds_t)(first % 1000) * 1000;
  setitimer(ITIMER_REAL, &t, NULL);
}
static void disarm(void) {
  struct itimerval off = {{0, 0}, {0, 0}};
  setitimer(ITIMER_REAL, &off, NULL);
  deadline_armed = 0;
}

static void connect_client(const char *token, size_t token_len) {
  struct sockaddr_un addr = {.sun_family = AF_UNIX};
  size_t n = strlen(socket_name);
  memcpy(addr.sun_path + 1, socket_name, n); /* leading NUL: abstract namespace */
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0 || connect(fd, (struct sockaddr *)&addr,
                        (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + n)) != 0)
    _exit(71);
  sock = fd;
  unsigned char pid[4];
  put_u32(pid, (uint32_t)getpid());
  send_frame('H', pid, 4, token, token_len);
}

/* fork(2) copies only the calling thread: any other thread's locks would be lost. */
static int thread_count(void) {
  char buf[4096];
  int fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  ssize_t n = read(fd, buf, sizeof buf - 1);
  close(fd);
  if (n <= 0) return -1;
  buf[n] = 0;
  char *t = strstr(buf, "\nThreads:");
  return t ? atoi(t + 9) : -1;
}

static void branch(const unsigned char *token, size_t len) {
  if (len == 0 || len > TOKEN_MAX) {
    send_error("bad branch token");
    return;
  }
  int threads = thread_count();
  if (threads != 1) {
    char msg[128];
    snprintf(msg, sizeof msg, "cannot branch: node runs %d threads (background mining or storage)", threads);
    send_error(msg);
    return;
  }
  char copy[TOKEN_MAX];
  memcpy(copy, token, len);
  pid_t pid = fork();
  if (pid == 0) {
    close(sock);
    connect_client(copy, len);
    return; /* the child keeps serving, now as an independent chain */
  }
  if (pid < 0) {
    char msg[128];
    snprintf(msg, sizeof msg, "fork failed: %s", strerror(errno));
    send_error(msg);
    return;
  }
  unsigned char out[4];
  put_u32(out, (uint32_t)pid);
  send_frame('b', out, 4, NULL, 0);
}

static void *symbol(void *lib, const char *name) {
  void *p = dlsym(lib, name);
  if (!p) fatal("addon lacks C ABI symbol", name);
  return p;
}

int main(int argc, char **argv) {
  const char *name = getenv("ZEVM_COW_SOCKET"), *token = getenv("ZEVM_COW_TOKEN");
  if (argc != 3 || !name || !token || strlen(name) >= sizeof socket_name || strlen(token) > TOKEN_MAX)
    fatal("usage", "ZEVM_COW_SOCKET=.. ZEVM_COW_TOKEN=.. zevm-cow-host <zevm.node> <config json>");
  strcpy(socket_name, name);
  char root_token[TOKEN_MAX + 1];
  strcpy(root_token, token);
  unsetenv("ZEVM_COW_TOKEN");

  void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!lib) fatal("cannot load addon", dlerror());
  uint32_t (*abi)(void) = (uint32_t(*)(void))symbol(lib, "zevm_abi_version");
  if (abi() != 1) fatal("unsupported ZEVM ABI version", "expected 1");
  create_fn create = (create_fn)symbol(lib, "zevm_node_create");
  rpc_fn rpc = (rpc_fn)symbol(lib, "zevm_node_rpc");
  free_fn release = (free_fn)symbol(lib, "zevm_node_free_response");
  ZevmNode *node = create(argv[2]);
  if (!node) fatal("zevm_node_create rejected the config", argv[2]);

  struct sigaction sa = {.sa_handler = on_timer, .sa_flags = SA_RESTART};
  sigaction(SIGALRM, &sa, NULL);
  signal(SIGCHLD, SIG_IGN); /* the kernel reaps exited branches */
  signal(SIGPIPE, SIG_IGN);
  connect_client(root_token, strlen(root_token));

  unsigned char *buf = NULL;
  size_t cap = 0;
  for (;;) {
    unsigned char head[5];
    if (!read_all(head, sizeof head, 1)) _exit(0);
    uint32_t len = get_u32(head);
    if (len > MAX_FRAME) fatal("protocol", "frame too large");
    if (len + 1u > cap) {
      free(buf);
      cap = len + 1u;
      buf = malloc(cap);
      if (!buf) fatal("out of memory", "request");
    }
    if (len) read_all(buf, len, 0);
    if (head[4] == 'B') {
      branch(buf, len);
    } else if (head[4] == 'R' && len >= 4) {
      unsigned char *out = NULL;
      size_t out_len = 0;
      arm(get_u32(buf));
      int rc = rpc(node, (const char *)buf + 4, len - 4, &out, &out_len);
      disarm();
      if (rc != 0) {
        char msg[64];
        snprintf(msg, sizeof msg, "zevm_node_rpc returned %d", rc);
        send_error(msg);
      } else if (!out) {
        send_frame('n', NULL, 0, NULL, 0);
      } else {
        send_frame('r', out, out_len, NULL, 0);
        release(out, out_len);
      }
    } else {
      fatal("protocol", "unknown frame");
    }
  }
}
