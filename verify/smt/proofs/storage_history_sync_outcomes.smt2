;; ==========================================================================
;; Theorem : storage_history_sync_outcomes
;; Suite   : verify/smt/run_smt_suite.py (generated; do not edit by hand)
;; Claim   :
;;   For every interrupt prefix and terminal status, the POSIX fsync
;;   fallback attempts at most 64 calls. Only success or an unsupported directory
;;   operation can return normally. A storage error is never swallowed.
;; Notes   :
;;   Status 0 is SUCCESS, 1 is INVAL and larger values are other
;;   non-INTR errors. Models raw fsync after obtaining a readable handle. Excludes
;;   the Darwin fast path and actual durability of the underlying filesystem.
;; Method  : assert hypotheses and NOT(claim). Expected `unsat`: no
;;           counterexample exists over the full bit-precise input space.
;; Modeled Zig source:
;; --- src/database/kv/durable.zig:46 (fsyncDescriptor)
;;   | fn fsyncDescriptor(fd: std.posix.fd_t) SyncError!Outcome {
;;   |     var interrupts: u32 = 0;
;;   |     while (interrupts < max_interrupts) : (interrupts += 1) {
;;   |         const errno = if (comptime builtin.os.tag == .linux and !builtin.link_libc)
;;   |             std.os.linux.errno(std.os.linux.fsync(fd))
;;   |         else
;;   |             std.c.errno(std.c.fsync(fd));
;;   |         switch (errno) {
;;   |             .SUCCESS => return .synced,
;;   |             .INTR => continue,
;;   |             .INVAL => return .unsupported,
;;   |             .IO => return error.InputOutput,
;;   |             .NOSPC => return error.NoSpaceLeft,
;;   |             .DQUOT => return error.DiskQuota,
;;   |             .ROFS => return error.ReadOnlyFileSystem,
;;   |             .BADF => return error.BadSyncHandle,
;;   |             else => return error.Unexpected,
;;   |         }
;;   |     }
;;   |     return error.Unexpected;
;;   | }
;; --- src/database/kv/durable.zig:74 (syncFile)
;;   | pub fn syncFile(file: std.Io.File, full: bool) !void {
;;   |     if (comptime !has_posix_fsync) return file.sync(native_io.handle());
;;   |     if (comptime builtin.os.tag.isDarwin()) {
;;   |         if (full) {
;;   |             // Not every file system supports the full flush; fall back to fsync.
;;   |             // A shutdown signal is not that case: retry, or data stays in the drive cache.
;;   |             for (0..max_interrupts) |_| {
;;   |                 const rc = std.c.fcntl(file.handle, darwin_full_fsync, @as(c_int, 0));
;;   |                 if (rc >= 0) return;
;;   |                 if (std.c.errno(rc) != .INTR) break;
;;   |             }
;;   |         }
;;   |     }
;;   |     switch (try fsyncDescriptor(file.handle)) {
;;   |         .synced => {},
;;   |         // A data file that cannot be synced gives no durability at all.
;;   |         .unsupported => return error.SyncUnsupported,
;;   |     }
;;   | }
;; --- src/database/kv/durable.zig:94 (syncDir)
;;   | pub fn syncDir(dir: std.Io.Dir) !void {
;;   |     if (comptime !has_posix_fsync) return;
;;   |     const readable = try dir.openDir(native_io.handle(), ".", .{ .iterate = true });
;;   |     defer readable.close(native_io.handle());
;;   |     // `unsupported` means the file system has no directory fsync. The rename
;;   |     // or create it would have covered is still atomic, so this is not an error.
;;   |     _ = try fsyncDescriptor(readable.handle);
;;   | }
;; --- src/database/disk_store.zig:79 (openWithOptions)
;;   |     pub fn openWithOptions(allocator: std.mem.Allocator, path: []const u8, options: Options) !DiskStore {
;;   |         try std.Io.Dir.cwd().createDirPath(native_io.handle(), path);
;;   |         const dir = try std.Io.Dir.cwd().openDir(native_io.handle(), path, .{ .iterate = true });
;;   |         errdefer dir.close(native_io.handle());
;;   |         const kv_path = try std.Io.Dir.path.join(allocator, &.{ path, kv_dir_name });
;;   |         defer allocator.free(kv_path);
;;   |         const db = try allocator.create(kv.Db);
;;   |         errdefer allocator.destroy(db);
;;   |         db.* = try kv.Db.open(allocator, kv_path, options.kv);
;;   |         errdefer db.deinit();
;;   |         try durable.syncDir(dir);
;;   |         var store = DiskStore{
;;   |             .allocator = allocator,
;;   |             .dir = dir,
;;   |             .db = db,
;;   |             .state = DiskStateStore.init(allocator, db),
;;   |             .options = options,
;;   |             .tracker = dirty_tracker.DirtyTracker.init(allocator),
;;   |             .recovered_torn_bytes = db.recovered_torn_bytes,
;;   |         };
;;   |         errdefer store.releaseMemory();
;;   |         try store.recover();
;;   |         return store;
;;   |     }
;; ==========================================================================
(set-info :smt-lib-version 2.6)
(set-info :status unsat)
(set-logic QF_BV)
(define-sort Word () (_ BitVec 256))
(define-sort U64 () (_ BitVec 64))

(declare-const interrupts (_ BitVec 32))
(declare-const status (_ BitVec 8))
(declare-const directory Bool)
(define-fun exhausted () Bool (bvuge interrupts (_ bv64 32)))
(define-fun calls () (_ BitVec 32) (ite exhausted (_ bv64 32) (bvadd interrupts (_ bv1 32))))
(define-fun outcome () (_ BitVec 8) (ite exhausted #xff status))
(define-fun accepted () Bool (or (= outcome #x00) (and directory (= outcome #x01))))

;; ---- Negated claim (a model would be a counterexample)
(assert (not (and (bvugt calls (_ bv0 32)) (bvule calls (_ bv64 32))
      (= (bvule calls interrupts) exhausted)
      (=> (or exhausted (bvuge status #x02)) (not accepted))
      (=> (not exhausted) (and (= outcome status)
           (= accepted (bvule status (ite directory #x01 #x00))))))))
(check-sat)
(exit)
