// Freestanding ARM64 runtime grafted into the Windows addon by bridge/bind.mjs.
//
// It replaces two load-time dependencies of zevm.node:
//   node.exe          -> Node-API entry points looked up in whichever process hosts us
//   VCRUNTIME140.dll  -> the six symbols the addon uses, implemented here
//
// Build rules: no CRT, no imports, no absolute relocations (bind.mjs enforces them).
#include <arm_neon.h>
#include <stddef.h>
#include <stdint.h>

#define EXPORT __declspec(dllexport)
typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;

// bind.mjs fills this in the output image. All values are RVAs in that image.
EXPORT struct {
  u32 get_module_handle_w; // KERNEL32 IAT slot, bound by the OS before our entry
  u32 get_proc_address;    // KERNEL32 IAT slot
  u32 original_entry;
  u32 reserved;
} zevm_bridge_config = {1, 1, 1, 1}; // nonzero: keeps the struct in file-backed .data

// ---- Node-API -------------------------------------------------------------

#define NAPI_FUNCTIONS(X) \
  X(napi_check_object_type_tag) X(napi_create_async_work) X(napi_create_bigint_uint64) \
  X(napi_create_buffer_copy) X(napi_create_error) X(napi_create_external) \
  X(napi_create_int32) X(napi_create_promise) X(napi_create_reference) \
  X(napi_create_string_utf8) X(napi_create_uint32) X(napi_define_properties) \
  X(napi_delete_async_work) X(napi_delete_reference) X(napi_get_and_clear_last_exception) \
  X(napi_get_cb_info) X(napi_get_null) X(napi_get_undefined) \
  X(napi_get_value_bigint_uint64) X(napi_get_value_double) X(napi_get_value_external) \
  X(napi_get_value_string_utf8) X(napi_is_exception_pending) X(napi_queue_async_work) \
  X(napi_reject_deferred) X(napi_resolve_deferred) X(napi_throw_error) \
  X(napi_throw_type_error) X(napi_type_tag_object) X(napi_typeof)

// Each thunk tail-calls its target, so arguments, stack and LR reach it untouched.
#define THUNK(name) \
  void* slot_##name; \
  EXPORT __attribute__((naked)) void name(void) { \
    __asm__("adrp x16, slot_" #name "\n ldr x16, [x16, :lo12:slot_" #name "]\n br x16"); \
  }
NAPI_FUNCTIONS(THUNK)

typedef void* (*GetModuleHandleWFn)(const u16*);
typedef void* (*GetProcAddressFn)(void*, const char*);

static int bind_from(void* module, GetProcAddressFn get_proc) {
  if (!module) return 0;
#define BIND(name) if (!(slot_##name = get_proc(module, #name))) return 0;
  NAPI_FUNCTIONS(BIND)
  return 1;
}

EXPORT int zevm_bridge_entry(u8* image, u32 reason, void* reserved) {
  if (reason == 1) { // DLL_PROCESS_ATTACH
    GetModuleHandleWFn get_module = *(GetModuleHandleWFn*)(image + zevm_bridge_config.get_module_handle_w);
    GetProcAddressFn get_proc = *(GetProcAddressFn*)(image + zevm_bridge_config.get_proc_address);
    // The process image first (node, renamed node, Electron, Bun), then shared-library
    // Node embedders. Handles only: this must not load anything under the loader lock.
    if (!bind_from(get_module(NULL), get_proc) &&
        !bind_from(get_module(u"libnode.dll"), get_proc) &&
        !bind_from(get_module(u"node.dll"), get_proc))
      return 0; // LoadLibrary fails cleanly; no half-bound addon can run
  }
  return ((int (*)(void*, u32, void*))(image + zevm_bridge_config.original_entry))(image, reason, reserved);
}

// ---- VCRUNTIME140 subset --------------------------------------------------

#define LOAD(T, p) (((const struct __attribute__((packed)) { T v; }*)(p))->v)
#define STORE(T, p, x) (((struct __attribute__((packed)) { T v; }*)(p))->v = (x))

// Every branch loads all bytes it needs before storing, so overlap is safe for n <= 64.
static inline void move_small(u8* d, const u8* s, size_t n) {
  if (n >= 32) {
    uint8x16_t a = vld1q_u8(s), b = vld1q_u8(s + 16), c = vld1q_u8(s + n - 32), e = vld1q_u8(s + n - 16);
    vst1q_u8(d, a); vst1q_u8(d + 16, b); vst1q_u8(d + n - 32, c); vst1q_u8(d + n - 16, e);
  } else if (n >= 16) {
    uint8x16_t a = vld1q_u8(s), b = vld1q_u8(s + n - 16);
    vst1q_u8(d, a); vst1q_u8(d + n - 16, b);
  } else if (n >= 8) {
    u64 a = LOAD(u64, s), b = LOAD(u64, s + n - 8);
    STORE(u64, d, a); STORE(u64, d + n - 8, b);
  } else if (n >= 4) {
    u32 a = LOAD(u32, s), b = LOAD(u32, s + n - 4);
    STORE(u32, d, a); STORE(u32, d + n - 4, b);
  } else if (n) {
    u8 a = s[0], b = s[n >> 1], c = s[n - 1];
    d[0] = a; d[n >> 1] = b; d[n - 1] = c;
  }
}

EXPORT void* memmove(void* dst, const void* src, size_t n) {
  u8* d = dst;
  const u8* s = src;
  if (n <= 64) { move_small(d, s, n); return dst; }
  if ((size_t)(d - s) >= n) { // forward is safe: dst is below src or past its end
    uint8x16x4_t tail = vld1q_u8_x4(s + n - 64);
    u8* tail_at = d + n - 64;
    for (; n > 64; n -= 64, s += 64, d += 64) vst1q_u8_x4(d, vld1q_u8_x4(s));
    vst1q_u8_x4(tail_at, tail);
  } else {
    uint8x16x4_t head = vld1q_u8_x4(s);
    for (; n > 64; n -= 64) vst1q_u8_x4(d + n - 64, vld1q_u8_x4(s + n - 64));
    vst1q_u8_x4(dst, head);
  }
  return dst;
}

EXPORT void* memcpy(void* dst, const void* src, size_t n) { return memmove(dst, src, n); }

EXPORT void* memset(void* dst, int value, size_t n) {
  u8* d = dst;
  uint8x16_t v = vdupq_n_u8((u8)value);
  if (n >= 16) {
    u8* last = d + n - 16;
    for (; n >= 64; n -= 64, d += 64) {
      vst1q_u8(d, v); vst1q_u8(d + 16, v); vst1q_u8(d + 32, v); vst1q_u8(d + 48, v);
    }
    for (; n >= 16; n -= 16, d += 16) vst1q_u8(d, v);
    vst1q_u8(last, v);
  } else {
    for (size_t i = 0; i < n; i++) ((volatile u8*)d)[i] = (u8)value;
  }
  return dst;
}

EXPORT int memcmp(const void* pa, const void* pb, size_t n) {
  const u8 *a = pa, *b = pb;
  for (; n >= 16; n -= 16, a += 16, b += 16)
    if (vminvq_u8(vceqq_u8(vld1q_u8(a), vld1q_u8(b))) != 0xff) break;
  for (; n; n--, a++, b++)
    if (*a != *b) return *a < *b ? -1 : 1;
  return 0;
}

EXPORT void* memchr(const void* p, int value, size_t n) {
  const u8* s = p;
  uint8x16_t v = vdupq_n_u8((u8)value);
  for (; n >= 16; n -= 16, s += 16) {
    uint8x16_t hit = vceqq_u8(vld1q_u8(s), v);
    u64 mask = vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(hit), 4)), 0);
    if (mask) return (void*)(s + (__builtin_ctzll(mask) >> 2));
  }
  for (; n; n--, s++)
    if (*s == (u8)value) return (void*)s;
  return NULL;
}

// Rust unwind tables name this personality. The addon imports no _CxxThrowException, so
// it never raises a C++ exception itself; bind.mjs refuses an input that does. For any
// foreign exception passing through, "keep searching" is the correct answer.
EXPORT int __CxxFrameHandler3(void* record, void* frame, void* context, void* dispatcher) {
  (void)record; (void)frame; (void)context; (void)dispatcher;
  return 1; // ExceptionContinueSearch
}
