/*
 * Binds a Node-API addon to whichever process loaded it.
 *
 * graft.mjs links this file without a C runtime, appends it to a Windows x64
 * addon, points the addon's napi_register_module_v1 export at
 * zevm_host_init, and drops the static import of "node.exe". The first
 * registration then looks up each napi_* function in the running program and
 * writes it into the import slot the addon already calls through, so calls
 * cost what they cost before.
 */
typedef unsigned int u32;
typedef unsigned long long u64;
typedef void *(__stdcall *get_module_fn)(const unsigned short *);
typedef void *(__stdcall *get_proc_fn)(void *, const char *);
typedef int(__stdcall *protect_fn)(void *, u64, u32, u32 *);
typedef void *(*init_fn)(void *, void *);
typedef int (*throw_fn)(void *, const char *, const char *);

#define PAGE_READWRITE 4
enum { UNBOUND = 0, BINDING = 1, BOUND = 2 };

/* RVAs into the grafted image. graft.mjs fills these in. */
__declspec(dllexport) extern const volatile u32 zevm_host_cfg[8];
const volatile u32 zevm_host_cfg[8] = {0};
#define CFG_SELF zevm_host_cfg[0]       /* this array */
#define CFG_GET_MODULE zevm_host_cfg[1] /* import slot of GetModuleHandleW */
#define CFG_GET_PROC zevm_host_cfg[2]   /* import slot of GetProcAddress */
#define CFG_INIT zevm_host_cfg[3]       /* original napi_register_module_v1 */
#define CFG_SLOTS zevm_host_cfg[4]      /* first napi_* import slot */
#define CFG_NAMES zevm_host_cfg[5]      /* lookup table, one entry per slot */
#define CFG_COUNT zevm_host_cfg[6]

static long state;

static void *find_host(get_module_fn module, get_proc_fn proc) {
  /* Shared-library builds of Node and NW.js export Node-API from a DLL.
   * Only modules already in the process count: loading one would create a
   * second, uninitialised runtime. */
  const unsigned short *names[] = {0, L"libnode.dll", L"node.dll"};
  for (int i = 0; i < 3; i++) {
    void *handle = module(names[i]);
    if (handle && proc(handle, "napi_define_properties")) return handle;
  }
  return 0;
}

static int bind(char *base, get_module_fn module, get_proc_fn proc, void *host) {
  void **slots = (void **)(base + CFG_SLOTS);
  const u64 *names = (const u64 *)(base + CFG_NAMES);
  u32 count = CFG_COUNT, old;
  /* Check everything first: a partly bound addon would crash later. */
  for (u32 i = 0; i < count; i++)
    if (!proc(host, base + names[i] + 2)) return 0;
  protect_fn protect = (protect_fn)proc(module(L"kernel32.dll"), "VirtualProtect");
  if (!protect || !protect(slots, count * 8ull, PAGE_READWRITE, &old)) return 0;
  for (u32 i = 0; i < count; i++) slots[i] = proc(host, base + names[i] + 2);
  protect(slots, count * 8ull, old, &old);
  return 1;
}

__declspec(dllexport) void *zevm_host_init(void *env, void *exports) {
  char *base = (char *)zevm_host_cfg;
  /* Hide where base came from. The compiler otherwise treats every read outside
   * zevm_host_cfg as unreachable and deletes the binding code. */
  __asm__("" : "+r"(base));
  base -= CFG_SELF;
  get_module_fn module = *(get_module_fn *)(base + CFG_GET_MODULE);
  get_proc_fn proc = *(get_proc_fn *)(base + CFG_GET_PROC);
  /* Worker threads register the same image concurrently. */
  for (;;) {
    long seen = UNBOUND;
    if (__atomic_load_n(&state, __ATOMIC_ACQUIRE) == BOUND) break;
    if (!__atomic_compare_exchange_n(&state, &seen, BINDING, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
      __builtin_ia32_pause();
      continue;
    }
    void *host = find_host(module, proc);
    int ok = host && bind(base, module, proc, host);
    __atomic_store_n(&state, ok ? BOUND : UNBOUND, __ATOMIC_RELEASE);
    if (ok) break;
    throw_fn fail = host ? (throw_fn)proc(host, "napi_throw_error") : 0;
    if (fail) fail(env, "ZEVM_HOST_NODE_API", "This program does not export every Node-API function @evmts/zevm needs");
    return 0;
  }
  return ((init_fn)(base + CFG_INIT))(env, exports);
}
