//! WASM implementations of the four EIP-2537 operations that Voltaire
//! normally links from its Rust archive.
const std = @import("std");
const blst = @cImport(@cInclude("blst.h"));

const fp_modulus = [48]u8{
    0x1a, 0x01, 0x11, 0xea, 0x39, 0x7f, 0xe6, 0x9a, 0x4b, 0x1b, 0xa7, 0xb6,
    0x43, 0x4b, 0xac, 0xd7, 0x64, 0x77, 0x4b, 0x84, 0xf3, 0x85, 0x12, 0xbf,
    0x67, 0x30, 0xd2, 0xa0, 0xf6, 0xb0, 0xf6, 0x24, 0x1e, 0xab, 0xff, 0xfe,
    0xb1, 0x53, 0xff, 0xff, 0xb9, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xaa, 0xab,
};

comptime {
    @export(&Group(.g1).add, .{ .name = "bls12_381_g1_add", .visibility = .hidden });
    @export(&Group(.g1).msm, .{ .name = "bls12_381_g1_multiexp", .visibility = .hidden });
    @export(&Group(.g2).add, .{ .name = "bls12_381_g2_add", .visibility = .hidden });
    @export(&Group(.g2).msm, .{ .name = "bls12_381_g2_multiexp", .visibility = .hidden });
}

fn Group(comptime group: enum { g1, g2 }) type {
    const prefix = if (group == .g1) "blst_p1" else "blst_p2";
    const point = @field(blst, prefix);
    const affine = @field(blst, prefix ++ "_affine");
    const slot_count = if (group == .g1) 2 else 4;
    const point_len = slot_count * 64;

    return struct {
        fn components(p: *affine) [slot_count]*blst.blst_fp {
            return if (group == .g1)
                .{ &p.x, &p.y }
            else
                .{ &p.x.fp[0], &p.x.fp[1], &p.y.fp[0], &p.y.fp[1] };
        }

        fn decode(bytes: *const [point_len]u8, subgroup_check: bool) ?affine {
            if (std.mem.allEqual(u8, bytes, 0)) return std.mem.zeroes(affine);
            var result: affine = undefined;
            for (components(&result), 0..) |fp, i| {
                const slot = bytes[i * 64 ..][0..64];
                if (!std.mem.allEqual(u8, slot[0..16], 0)) return null;
                if (std.mem.order(u8, slot[16..64], &fp_modulus) != .lt) return null;
                blst.blst_fp_from_bendian(fp, slot[16..64]);
            }
            if (!@field(blst, prefix ++ "_affine_on_curve")(&result)) return null;
            if (subgroup_check and !@field(blst, prefix ++ "_affine_in_" ++ @tagName(group))(&result)) {
                return null;
            }
            return result;
        }

        fn encode(out: *[point_len]u8, p: *const point) void {
            @memset(out, 0);
            if (@field(blst, prefix ++ "_is_inf")(p)) return;
            var result: affine = undefined;
            @field(blst, prefix ++ "_to_affine")(&result, p);
            for (components(&result), 0..) |fp, i| {
                blst.blst_bendian_from_fp(out[i * 64 + 16 ..][0..48], fp);
            }
        }

        fn add(input: [*]const u8, len: u32, output: [*]u8, output_len: u32) callconv(.c) c_int {
            if (len != 2 * point_len or output_len < point_len) return 1;
            const first = decode(input[0..point_len], false) orelse return 2;
            const second = decode(input[point_len..][0..point_len], false) orelse return 2;
            var sum: point = undefined;
            @field(blst, prefix ++ "_from_affine")(&sum, &first);
            @field(blst, prefix ++ "_add_or_double_affine")(&sum, &sum, &second);
            encode(output[0..point_len], &sum);
            return 0;
        }

        fn msm(input: [*]const u8, len: u32, output: [*]u8, output_len: u32) callconv(.c) c_int {
            const pair_len = point_len + 32;
            if (len == 0 or len % pair_len != 0 or output_len < point_len) return 1;
            var sum: point = std.mem.zeroes(point);
            var offset: usize = 0;
            while (offset < len) : (offset += pair_len) {
                const pair = input[offset..][0..pair_len];
                const base_affine = decode(pair[0..point_len], true) orelse return 2;
                var scalar: blst.blst_scalar = undefined;
                if (!blst.blst_scalar_from_be_bytes(&scalar, pair[point_len..], 32)) continue;
                if (@field(blst, prefix ++ "_affine_is_inf")(&base_affine)) continue;
                var base: point = undefined;
                @field(blst, prefix ++ "_from_affine")(&base, &base_affine);
                var product: point = undefined;
                @field(blst, prefix ++ "_mult")(&product, &base, &scalar.b, 255);
                @field(blst, prefix ++ "_add_or_double")(&sum, &sum, &product);
            }
            encode(output[0..point_len], &sum);
            return 0;
        }
    };
}
