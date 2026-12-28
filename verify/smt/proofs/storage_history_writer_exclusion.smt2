;; ==========================================================================
;; Theorem : storage_history_writer_exclusion
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   Starting with zero or one owner, a nonblocking open, failed startup
;;   or release preserves single ownership. A competing opener cannot enter recovery.
;;   After the owner releases, the next successful opener owns the store alone.
;; Notes   :
;;   One inductive step for a single shared lock inode. Bits represent
;;   independent open handles. Assumes OS exclusive locking and alias resolution.
;;   The same protocol applies separately to the datadir and direct KV writers.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/database/kv/db.zig:90 (open)
;;   |     pub fn open(allocator: std.mem.Allocator, path: []const u8, options: Options) !Db {
;;   |         std.debug.assert(options.max_tables >= 2 and options.max_tables < merge_iter.max_sources);
;;   |         try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
;;   |         var dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{ .iterate = true });
;;   |         errdefer dir.close(native_io.handle());
;;   |         // Recovery deletes stray tables and truncates the log, so the lock comes first.
;;   |         const wal_file = dir.createFile(native_io.handle(), wal_name, .{
;;   |             .read = true,
;;   |             .truncate = false,
;;   |             .lock = .exclusive,
;;   |             .lock_nonblocking = true,
;;   |         }) catch |err| return if (err == error.WouldBlock) error.DataDirLocked else err;
;;   |         errdefer wal_file.close(native_io.handle());
;;   |         // Make the log's directory entry durable before any batch relies on it.
;;   |         try durable.syncDir(dir);
;;   |         var db = Db{
;;   |             .allocator = allocator,
;;   |             .dir = dir,
;;   |             .wal_file = wal_file,
;;   |             .options = options,
;;   |             .mem = memtable.Memtable.init(allocator),
;;   |             .cache = block_cache.BlockCache.init(allocator, options.cache_bytes),
;;   |         };
;;   |         errdefer db.releaseMemory();
;;   |         try db.recover();
;;   |         return db;
;;   |     }
;; --- src/node/datadir_lock.zig:29 (acquire)
;;   |     pub fn acquire(path: []const u8) !DatadirLock {
;;   |         if (comptime builtin.target.cpu.arch.isWasm()) return error.DataDirUnsupportedMode;
;;   |         std.debug.assert(path.len > 0);
;;   |         try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
;;   |         var dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{});
;;   |         defer dir.close(native_io.handle());
;;   |         const file = dir.createFile(native_io.handle(), file_name, .{
;;   |             .truncate = false,
;;   |             .lock = .exclusive,
;;   |             .lock_nonblocking = true,
;;   |         }) catch |err| return onUnavailable(err, path);
;;   |         return .{ .file = file };
;;   |     }
;; --- src/node/datadir_lock.zig:43 (release)
;;   |     pub fn release(self: *DatadirLock) void {
;;   |         if (comptime builtin.target.cpu.arch.isWasm()) return;
;;   |         const file = self.file orelse return;
;;   |         file.close(native_io.handle());
;;   |         self.file = null;
;;   |     }
;; --- src/node/datadir_lock.zig:52 (onUnavailable)
;;   | fn onUnavailable(err: std.Io.File.OpenError, path: []const u8) !DatadirLock {
;;   |     switch (err) {
;;   |         error.WouldBlock => {
;;   |             log.warn(.startup, "datadir_locked path={s} lock_file={s} hint=stop_the_node_that_owns_it", .{
;;   |                 path,
;;   |                 file_name,
;;   |             });
;;   |             return error.DataDirLocked;
;;   |         },
;;   |         error.FileLocksNotSupported => {
;;   |             log.warn(.startup, "datadir_lock_unsupported path={s} hint=use_a_filesystem_with_file_locks", .{path});
;;   |             return error.FileLocksNotSupported;
;;   |         },
;;   |         else => return err,
;;   |     }
;;   | }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const owners (_ BitVec 8))
(declare-const actor (_ BitVec 8))
(declare-const release Bool)
(declare-const supported Bool)
(declare-const startup_ok Bool)
(define-fun at-most-one ((bits (_ BitVec 8))) Bool (= (bvand bits (bvsub bits #x01)) #x00))
(define-fun free-owner ((bits (_ BitVec 8))) (_ BitVec 8) (bvand bits (bvnot actor)))
(define-fun enter () Bool (and (not release) supported (= owners #x00)))
(define-fun during () (_ BitVec 8) (ite enter (bvor owners actor) owners))
(define-fun after () (_ BitVec 8)
 (ite (or release (and enter (not startup_ok))) (free-owner during) during))
(define-fun other () Bool (distinct (free-owner owners) #x00))

;; ---- Hypotheses
; base_or_step
(assert (at-most-one owners))
; one_handle
(assert (and (at-most-one actor) (distinct actor #x00)))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (at-most-one during) (at-most-one after)
      (=> other (and (not enter) (= after owners)))
      (=> (and (not release) (or (not startup_ok) (not supported))) (= after owners))
      (=> (and release (= owners actor)) (= after #x00))
      (=> (and (= owners #x00) (not release) supported startup_ok) (= after actor)))))
(check-sat)
(exit)
