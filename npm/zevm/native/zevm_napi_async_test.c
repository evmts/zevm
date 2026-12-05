/* Fault injection for Node-API failures that a real Node process rarely hits.
 * Link with dead stripping so only the async paths and these stubs are used. */
#include <assert.h>

#include "zevm_napi.c"

static int exception_token, fallback_token, string_token;
static napi_value pending;
static napi_value rejection;
static bool fail_result_string;
static bool queue_throws;
static unsigned deleted_work, deleted_refs, freed_responses;

napi_status napi_is_exception_pending(napi_env env, bool* result) {
  (void)env;
  *result = pending != NULL;
  return napi_ok;
}

napi_status napi_get_and_clear_last_exception(napi_env env, napi_value* result) {
  (void)env;
  *result = pending;
  pending = NULL;
  return napi_ok;
}

napi_status napi_create_string_utf8(napi_env env, const char* str, size_t length, napi_value* result) {
  (void)env;
  (void)length;
  assert(pending == NULL);
  if (fail_result_string && strcmp(str, "response") == 0) {
    pending = (napi_value)&exception_token;
    return napi_pending_exception;
  }
  *result = (napi_value)&string_token;
  return napi_ok;
}

napi_status napi_create_error(napi_env env, napi_value code, napi_value message, napi_value* result) {
  (void)env;
  assert(pending == NULL);
  assert(code == (napi_value)&string_token && message == (napi_value)&string_token);
  *result = (napi_value)&fallback_token;
  return napi_ok;
}

napi_status napi_get_null(napi_env env, napi_value* result) {
  (void)env;
  (void)result;
  abort();
}

napi_status napi_get_undefined(napi_env env, napi_value* result) {
  (void)env;
  (void)result;
  abort();
}

napi_status napi_throw_error(napi_env env, const char* code, const char* message) {
  (void)env;
  (void)code;
  (void)message;
  abort();
}

napi_status napi_resolve_deferred(napi_env env, napi_deferred deferred, napi_value resolution) {
  (void)env;
  (void)deferred;
  (void)resolution;
  abort();
}

napi_status napi_reject_deferred(napi_env env, napi_deferred deferred, napi_value reason) {
  (void)env;
  assert(deferred != NULL && reason != NULL && pending == NULL && rejection == NULL);
  rejection = reason;
  return napi_ok;
}

napi_status napi_queue_async_work(napi_env env, napi_async_work work) {
  (void)env;
  assert(work != NULL);
  if (!queue_throws) return napi_generic_failure;
  pending = (napi_value)&exception_token;
  return napi_pending_exception;
}

napi_status napi_delete_reference(napi_env env, napi_ref ref) {
  (void)env;
  assert(ref != NULL);
  deleted_refs++;
  return napi_ok;
}

napi_status napi_delete_async_work(napi_env env, napi_async_work work) {
  (void)env;
  assert(work != NULL);
  deleted_work++;
  return napi_ok;
}

void zevm_node_destroy(ZevmNode* node) {
  (void)node;
  abort();
}

void zevm_node_free_response(unsigned char* response, size_t length) {
  assert(response != NULL && length == sizeof("response") - 1);
  free(response);
  freed_responses++;
}

const char* zevm_error_message(int code) {
  (void)code;
  abort();
}

static ZevmRpcAsyncWork* make_job(ZevmExecutionHandle* handle) {
  ZevmRpcAsyncWork* job = calloc(1, sizeof(*job));
  assert(job != NULL);
  job->wrapper = handle;
  handle->in_flight = true;
  job->request = malloc(1);
  assert(job->request != NULL);
  job->handle_ref = (napi_ref)job;
  job->work = (napi_async_work)job;
  job->deferred = (napi_deferred)job;
  rejection = NULL;
  return job;
}

int main(void) {
  ZevmExecutionHandle handle = {0};
  ZevmRpcAsyncWork* completed = make_job(&handle);
  completed->response = malloc(sizeof("response"));
  assert(completed->response != NULL);
  memcpy(completed->response, "response", sizeof("response"));
  completed->response_len = sizeof("response") - 1;
  fail_result_string = true;
  node_rpc_async_complete(NULL, napi_ok, completed);
  assert(!handle.in_flight && rejection == (napi_value)&exception_token);
  assert(deleted_work == 1 && deleted_refs == 1 && freed_responses == 1);

  queue_throws = true;
  queue_rpc_async(NULL, make_job(&handle));
  assert(!handle.in_flight && rejection == (napi_value)&exception_token);
  assert(deleted_work == 2 && deleted_refs == 2);

  queue_throws = false;
  queue_rpc_async(NULL, make_job(&handle));
  assert(!handle.in_flight && rejection == (napi_value)&fallback_token);
  assert(deleted_work == 3 && deleted_refs == 3);
  puts("native rpcAsync fault injection passed");
}
