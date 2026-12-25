/* Loads a zevm.node exactly as Node does (dlopen, RTLD_LAZY) and drives the
 * exported C ABI with one JSON-RPC request per input line. Node-API symbols are
 * provided as stubs that abort, because no JavaScript engine is present.
 * usage: probe <zevm.node> <requests.jsonl> */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <gnu/libc-version.h>

#define STUB(name) __attribute__((visibility("default"))) void name(void) { abort(); }
#include "napi_stubs.inc"

int main(int argc, char **argv) {
  if (argc != 3) return 64;
  printf("glibc %s\n", gnu_get_libc_version());
  void *lib = dlopen(argv[1], RTLD_LAZY);
  if (!lib) { printf("dlopen failed: %s\n", dlerror()); return 2; }
  void *(*create)(const char *) = (void *(*)(const char *))dlsym(lib, "zevm_node_create");
  int (*rpc)(void *, const char *, size_t, unsigned char **, size_t *) =
      (int (*)(void *, const char *, size_t, unsigned char **, size_t *))dlsym(lib, "zevm_node_rpc");
  void (*release)(unsigned char *, size_t) = (void (*)(unsigned char *, size_t))dlsym(lib, "zevm_node_free_response");
  const char *(*version)(void) = (const char *(*)(void))dlsym(lib, "zevm_version");
  if (!create || !rpc || !release || !version) { puts("missing ABI symbol"); return 3; }
  printf("zevm %s\n", version());
  void *node = create("{\"chain_id\":31337}");
  if (!node) { puts("node creation failed"); return 4; }
  FILE *in = fopen(argv[2], "r");
  if (!in) return 5;
  char *line = NULL;
  size_t room = 0;
  ssize_t length;
  while ((length = getline(&line, &room, in)) > 0) {
    if (line[length - 1] == '\n') length--;
    unsigned char *out = NULL;
    size_t size = 0;
    int status = rpc(node, line, (size_t)length, &out, &size);
    printf("%d %.*s\n", status, (int)size, out ? (char *)out : "");
    if (out) release(out, size);
  }
  return 0;
}
