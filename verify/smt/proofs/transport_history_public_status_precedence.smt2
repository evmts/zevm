;; ==========================================================================
;; Theorem : transport_history_public_status_precedence
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   A wrong target always returns 404. At root a non-POST returns
;;   405 regardless of Host. Only a POST to the root with an accepted Host,
;;   JSON content type and a body within the limit reaches the handler.
;; Notes   :
;;   Ordinary uncompressed requests with valid headers and supplied
;;   length on the public listener. WebSocket upgrades, preflights, byte
;;   parsing and downstream handler results are excluded. Zero means dispatch.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/rpc/server.zig:896 (handleRequest)
;;   | fn handleRequest(
;;   |     allocator: std.mem.Allocator,
;;   |     handlers: *const dispatcher.HandlerRegistry,
;;   |     request: *std.http.Server.Request,
;;   |     connection_reader: *DeadlineStreamReader,
;;   |     dispatch_mutex: ?*native_io.Mutex,
;;   |     limits: RpcServer.Options,
;;   |     stop_requested: ?*const std.atomic.Value(bool),
;;   | ) !bool {
;;   |     var cors_headers_buffer: [4]std.http.Header = undefined;
;;   |     const cors_headers = corsResponseHeaders(&cors_headers_buffer, limits);
;;   | 
;;   |     // Reject CL+TE request smuggling and compressed request bodies immediately.
;;   |     if (request.head.content_length != null and request.head.transfer_encoding != .none) {
;;   |         return respondEarlyAndClose(request, .bad_request, cors_headers);
;;   |     }
;;   |     if (request.head.transfer_compression != .identity) {
;;   |         return respondEarlyAndClose(request, .unsupported_media_type, cors_headers);
;;   |     }
;;   | 
;;   |     const req_headers = extractRequestHeaders(request);
;;   |     if (!isRootTarget(request.head.target)) {
;;   |         return respondEarlyAndClose(request, .not_found, cors_headers);
;;   |     }
;;   | 
;;   |     if (request.head.method == .GET) {
;;   |         const upgrade = websocket.Upgrade.inspect(request);
;;   |         if (upgrade.requested) {
;;   |             return handleUpgrade(allocator, handlers, request, connection_reader, dispatch_mutex, limits, req_headers, upgrade, stop_requested);
;;   |         }
;;   |     }
;;   | 
;;   |     // A CORS preflight is answered only for an allowed Host. Other methods
;;   |     // than POST get 405 before Host validation, so the published head limit
;;   |     // and method errors do not depend on the Host header.
;;   |     if (request.head.method == .OPTIONS and req_headers.is_cors_preflight and limits.cors_allow_origin != null) {
;;   |         if (!isAcceptedHost(req_headers, limits)) return respondEarlyAndClose(request, .bad_request, cors_headers);
;;   |         var preflight_buffer: [4]std.http.Header = undefined;
;;   |         return respondEarlyAndClose(request, .no_content, corsPreflightHeaders(&preflight_buffer, limits));
;;   |     }
;;   | 
;;   |     if (request.head.method != .POST) {
;;   |         return respondEarlyAndClose(request, .method_not_allowed, cors_headers);
;;   |     }
;;   | 
;;   |     if (!isAcceptedHost(req_headers, limits)) {
;;   |         return respondEarlyAndClose(request, .bad_request, cors_headers);
;;   |     }
;;   | 
;;   |     if (limits.jwt_secret) |jwt_secret| {
;;   |         const authorized = if (req_headers.authorization) |header_value|
;;   |             validateJwtAuthorizationNoAlloc(header_value, jwt_secret, native_io.timestamp(), limits.jwt_max_time_drift_seconds)
;;   |         else
;;   |             false;
;;   |         if (!authorized) {
;;   |             return respondEarlyAndClose(request, .unauthorized, &[_]std.http.Header{jwt_authenticate_header});
;;   |         }
;;   |     }
;;   | 
;;   |     if (request.head.content_length == null and request.head.transfer_encoding != .chunked) {
;;   |         return respondEarlyAndClose(request, .length_required, cors_headers);
;;   |     }
;;   | 
;;   |     if (!isJsonContentType(request.head.content_type)) {
;;   |         return respondEarlyAndClose(request, .unsupported_media_type, cors_headers);
;;   |     }
;;   | 
;;   |     const body_limit = limits.bodyLimit();
;;   |     if (request.head.content_length) |content_length| {
;;   |         if (content_length > body_limit) {
;;   |             return respondEarlyAndClose(request, .payload_too_large, cors_headers);
;;   |         }
;;   |     }
;;   | 
;;   |     connection_reader.beginBodyPhase(REQUEST_BODY_DEADLINE_MS);
;;   |     defer connection_reader.clearDeadline();
;;   | 
;;   |     var body_stack: [8192]u8 = undefined;
;;   |     const request_body = readRequestBodyInto(allocator, request, body_limit, &body_stack) catch |err| switch (err) {
;;   |         error.StreamTooLong => return respondEarlyAndClose(request, .payload_too_large, cors_headers),
;;   |         error.ReadFailed => {
;;   |             if (connection_reader.timed_out) {
;;   |                 return respondEarlyAndClose(request, .request_timeout, cors_headers);
;;   |             }
;;   |             return err;
;;   |         },
;;   |         else => return err,
;;   |     };
;;   |     defer if (request_body.owned) allocator.free(request_body.slice);
;;   | 
;;   |     if (connection_reader.isExpired()) {
;;   |         return respondEarlyAndClose(request, .request_timeout, cors_headers);
;;   |     }
;;   | 
;;   |     const policy = limits.requestPolicy();
;;   |     var resp_fb = native_io.stackFallback(4096, allocator);
;;   |     const resp_alloc = resp_fb.get();
;;   |     const response_body = blk: {
;;   |         if (dispatch_mutex) |mutex| {
;;   |             mutex.lock();
;;   |             defer mutex.unlock();
;;   |             const res = try handlePostWithPolicyAllocators(resp_alloc, allocator, request_body.slice, handlers, policy);
;;   |             // Run shadow comparison inside `dispatch_mutex` so concurrent mutating RPCs
;;   |             // always reach reference Geth in the exact same execution order as ZEVM.
;;   |             if (limits.shadow_diff) |shadow| {
;;   |                 if (res) |body| {
;;   |                     shadow.observe(allocator, limits.allow_engine_methods, request_body.slice, body);
;;   |                 } else {
;;   |                     shadow.observeNotification(allocator, limits.allow_engine_methods, request_body.slice);
;;   |                 }
;;   |             }
;;   |             break :blk res;
;;   |         }
;;   | 
;;   |         const res = try handlePostWithPolicyAllocators(resp_alloc, allocator, request_body.slice, handlers, policy);
;;   |         if (limits.shadow_diff) |shadow| {
;;   |             if (res) |body| {
;;   |                 shadow.observe(allocator, limits.allow_engine_methods, request_body.slice, body);
;;   |             } else {
;;   |                 shadow.observeNotification(allocator, limits.allow_engine_methods, request_body.slice);
;;   |             }
;;   |         }
;;   |         break :blk res;
;;   |     };
;;   | 
;;   |     const keep_alive = request.head.keep_alive;
;;   |     if (response_body) |body| {
;;   |         defer resp_alloc.free(body);
;;   | 
;;   |         var ok_headers_buffer: [5]std.http.Header = undefined;
;;   |         ok_headers_buffer[0] = json_content_type_header;
;;   |         @memcpy(ok_headers_buffer[1 .. 1 + cors_headers.len], cors_headers);
;;   |         try request.respond(body, .{
;;   |             .status = .ok,
;;   |             .keep_alive = keep_alive,
;;   |             .extra_headers = ok_headers_buffer[0 .. 1 + cors_headers.len],
;;   |         });
;;   |         return keep_alive;
;;   |     }
;;   | 
;;   |     try request.respond("", .{
;;   |         .status = .no_content,
;;   |         .keep_alive = keep_alive,
;;   |         .extra_headers = cors_headers,
;;   |     });
;;   |     return keep_alive;
;;   | }
;; --- src/rpc/server.zig:1197 (isRootTarget)
;;   | fn isRootTarget(target: []const u8) bool {
;;   |     return std.mem.eql(u8, target, "/");
;;   | }
;; --- src/rpc/server.zig:1201 (isJsonContentType)
;;   | fn isJsonContentType(content_type: ?[]const u8) bool {
;;   |     const raw_content_type = content_type orelse return false;
;;   |     var parts = std.mem.splitScalar(u8, raw_content_type, ';');
;;   |     const media_type = std.mem.trim(u8, parts.first(), " \t");
;;   | 
;;   |     return std.ascii.eqlIgnoreCase(media_type, "application/json");
;;   | }
;; --- src/rpc/server.zig:855 (respondEarlyAndClose)
;;   | fn respondEarlyAndClose(
;;   |     request: *std.http.Server.Request,
;;   |     status: std.http.Status,
;;   |     extra_headers: []const std.http.Header,
;;   | ) !bool {
;;   |     try request.respond("", .{
;;   |         .status = status,
;;   |         .keep_alive = false,
;;   |         .extra_headers = extra_headers,
;;   |     });
;;   |     return false;
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const root Bool) (declare-const post Bool)
(declare-const host Bool) (declare-const json Bool)
(declare-const bytes U64) (declare-const limit U64)
(define-fun status () (_ BitVec 16)
 (ite (not root) (_ bv404 16)
 (ite (not post) (_ bv405 16)
 (ite (not host) (_ bv400 16)
 (ite (not json) (_ bv415 16)
 (ite (bvugt bytes limit) (_ bv413 16) (_ bv0 16)))))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (= (= status (_ bv404 16)) (not root))
 (= (= status (_ bv405 16)) (and root (not post)))
 (= (= status (_ bv400 16)) (and root post (not host)))
 (= (= status (_ bv415 16)) (and root post host (not json)))
 (= (= status (_ bv413 16)) (and root post host json (bvult limit bytes)))
 (= (= status (_ bv0 16)) (and root post host json (bvule bytes limit))))))
(check-sat)
(exit)
