/// Provides symmetrical interfaces for both regular writers and bit writers
const std = @import("std");
const builtin = @import("builtin");
const Type = std.builtin.Type;
const Endian = std.builtin.Endian;

const Writer = std.Io.Writer;
const Reader = std.Io.Reader;

/// Whether type `T` is 0-bit at both comptime and runtime (void, u0, [0]T, etc.)
pub inline fn noData(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .null, .undefined, .void => true,
        .comptime_int,
        .comptime_float,
        .@"fn",
        .enum_literal,
        .frame,
        .@"anyframe",
        .@"opaque",
        => false,
        .int, .float => @bitSizeOf(T) == 0,
        .@"enum" => |e| noData(e.tag_type) or (e.fields.len <= 1 and e.is_exhaustive),
        .array => |a| a.len == 0 or noData(a.child),
        .vector => |a| a.len == 0 or noData(a.child),
        else => @bitSizeOf(T) == 0,
    };
}

const low_bit_mask = [9]u8{
    0b00000000,
    0b00000001,
    0b00000011,
    0b00000111,
    0b00001111,
    0b00011111,
    0b00111111,
    0b01111111,
    0b11111111,
};

/// A bit-level writer that wraps a `*std.Io.Writer`.
pub fn BitWriter(comptime endian: Endian) type {
    return struct {
        out: *Writer,
        bits: u8 = 0,
        count: u4 = 0,

        const Self = @This();

        pub fn init(out: *Writer) Self {
            return .{ .out = out };
        }

        /// Write the specified number of bits to the writer from the least significant bits of
        ///  the specified value. Bits will only be written to the writer when there
        ///  are enough to fill a byte.
        pub fn writeBits(self: *Self, value: anytype, num: u16) Writer.Error!void {
            const T = @TypeOf(value);
            const UT = @Int(.unsigned, @bitSizeOf(T));
            const U = if (@bitSizeOf(T) < 8) u8 else UT;

            var in: U = @as(UT, @bitCast(value));
            var in_count: u16 = num;

            if (self.count > 0) {
                const bits_free = 8 - self.count;
                if (num < bits_free) {
                    self.addBits(@truncate(in), @intCast(num));
                    return;
                }

                if (num == bits_free) {
                    self.addBits(@truncate(in), @intCast(num));
                    return self.flushBits();
                }

                switch (endian) {
                    .big => {
                        const bits = in >> @intCast(in_count - bits_free);
                        self.addBits(@truncate(bits), bits_free);
                    },
                    .little => {
                        self.addBits(@truncate(in), bits_free);
                        in >>= @intCast(bits_free);
                    },
                }
                in_count -= bits_free;
                try self.flushBits();
            }

            const full_bytes_left = in_count / 8;
            for (0..full_bytes_left) |_| {
                switch (endian) {
                    .big => {
                        const bits = in >> @intCast(in_count - 8);
                        try self.out.writeByte(@truncate(bits));
                    },
                    .little => {
                        try self.out.writeByte(@truncate(in));
                        if (U == u8) in = 0 else in >>= 8;
                    },
                }
                in_count -= 8;
            }

            self.addBits(@truncate(in), @intCast(in_count));
        }

        fn addBits(self: *Self, bits: u8, num: u4) void {
            if (num == 8) self.bits = bits else switch (endian) {
                .big => {
                    self.bits <<= @intCast(num);
                    self.bits |= bits & low_bit_mask[num];
                },
                .little => {
                    const pos = bits << @intCast(self.count);
                    self.bits |= pos;
                },
            }
            self.count += num;
        }

        /// Flush any remaining bits to the writer, filling unused bits with 0s.
        pub fn flushBits(self: *Self) Writer.Error!void {
            if (self.count == 0) return;
            if (endian == .big) self.bits <<= @intCast(8 - self.count);
            try self.out.writeByte(self.bits);
            self.bits = 0;
            self.count = 0;
        }
    };
}

/// A bit-level reader that wraps a `*std.Io.Reader`.
pub fn BitReader(comptime endian: Endian) type {
    return struct {
        in: *Reader,
        bits: u8 = 0,
        count: u4 = 0,

        const Self = @This();

        pub fn init(in: *Reader) Self {
            return .{ .in = in };
        }

        fn Bits(comptime T: type) type {
            return struct { T, u16 };
        }

        fn initBits(comptime T: type, out: anytype, num: u16) Bits(T) {
            const UT = @Int(.unsigned, @bitSizeOf(T));
            return .{
                @bitCast(@as(UT, @intCast(out))),
                num,
            };
        }

        /// Reads `num` bits, returning them in the least significant end of `T`.
        /// Returns `error.EndOfStream` if there are not enough bits available.
        pub fn readBitsNoEof(self: *Self, comptime T: type, num: u16) Reader.Error!T {
            const b, const c = try self.readBitsTuple(T, num);
            if (c < num) return error.EndOfStream;
            return b;
        }

        pub fn readBitsTuple(self: *Self, comptime T: type, num: u16) Reader.Error!Bits(T) {
            const UT = @Int(.unsigned, @bitSizeOf(T));
            const U = if (@bitSizeOf(T) < 8) u8 else UT;

            if (num <= self.count) return initBits(T, self.removeBits(@intCast(num)), num);

            var out_count: u16 = self.count;
            var out: U = self.removeBits(self.count);

            const full_bytes_left = (num - out_count) / 8;

            for (0..full_bytes_left) |_| {
                const byte = self.in.takeByte() catch |err| switch (err) {
                    error.EndOfStream => return initBits(T, out, out_count),
                    else => |e| return e,
                };

                switch (endian) {
                    .big => {
                        if (U == u8) out = 0 else out <<= 8;
                        out |= byte;
                    },
                    .little => {
                        const pos = @as(U, byte) << @intCast(out_count);
                        out |= pos;
                    },
                }
                out_count += 8;
            }

            const bits_left = num - out_count;
            const keep = 8 - bits_left;

            if (bits_left == 0) return initBits(T, out, out_count);

            const final_byte = self.in.takeByte() catch |err| switch (err) {
                error.EndOfStream => return initBits(T, out, out_count),
                else => |e| return e,
            };

            switch (endian) {
                .big => {
                    out <<= @intCast(bits_left);
                    out |= final_byte >> @intCast(keep);
                    self.bits = final_byte & low_bit_mask[keep];
                },
                .little => {
                    const pos = @as(U, final_byte & low_bit_mask[bits_left]) << @intCast(out_count);
                    out |= pos;
                    self.bits = final_byte >> @intCast(bits_left);
                },
            }

            self.count = @intCast(keep);
            return initBits(T, out, num);
        }

        fn removeBits(self: *Self, num: u4) u8 {
            if (num == 8) {
                self.count = 0;
                return self.bits;
            }

            const keep = self.count - num;
            const bits = switch (endian) {
                .big => self.bits >> @intCast(keep),
                .little => self.bits & low_bit_mask[num],
            };
            switch (endian) {
                .big => self.bits &= low_bit_mask[keep],
                .little => self.bits >>= @intCast(num),
            }

            self.count = keep;
            return bits;
        }

        pub fn alignToByte(self: *Self) void {
            self.bits = 0;
            self.count = 0;
        }
    };
}

/// Writes any integer to a `BitWriter`
/// Also works with values which can be @bitCast-ed into an unsigned integer of the same width (floats, packed structs, etc)
/// Writing counterpart to `bitReadInt`
/// Bit counterpart to `byteWriteInt`
pub fn bitWriteInt(bit_writer: anytype, comptime Int: type, int: Int) Writer.Error!void {
    if (noData(Int)) return;

    const U: type = @Int(.unsigned, @bitSizeOf(Int));
    return bit_writer.writeBits(@as(U, @bitCast(int)), @bitSizeOf(Int));
}

/// Reads any integer from a `BitReader`
/// Returns an error on EOF
/// Also works with values which can be @bitCast-ed into an unsigned integer of the same width (floats, packed structs, etc)
/// Reading counterpart to `bitWriteInt`
/// Bit counterpart to `byteReadInt`
pub fn bitReadInt(bit_reader: anytype, comptime Int: type) Reader.Error!Int {
    if (noData(Int)) return @as(Int, undefined);

    const U: type = @Int(.unsigned, @bitSizeOf(Int));
    return @bitCast(try bit_reader.readBitsNoEof(U, @bitSizeOf(U)));
}

/// Writes an enum from a `BitReader`
/// Writing counterpart to `bitReadEnum`
/// Bit counterpart to `byteWriteEnum`
pub fn bitWriteEnum(bit_writer: anytype, comptime Enum: type, tag: Enum) Writer.Error!void {
    const TagInt: type = @typeInfo(Enum).@"enum".tag_type;
    return bitWriteInt(bit_writer, TagInt, @intFromEnum(tag));
}

/// Reads an enum from a `BitReader`
/// Returns an error on EOF
/// Returns an error on an invalid tag
/// Reading counterpart to `bitWriteEnum`
/// Bit counterpart to `byteReadEnum`
pub fn bitReadEnum(bit_reader: anytype, comptime Enum: type) (Reader.Error || error{Corrupt})!Enum {
    const TagInt: type = @typeInfo(Enum).@"enum".tag_type;
    const tag_int: TagInt = try bitReadInt(bit_reader, TagInt);
    return std.enums.fromInt(Enum, tag_int) orelse error.Corrupt;
}

/// Writes any integer to a regular writer
/// Also works with values which can be @bitCast-ed into an unsigned integer of the same width (floats, packed structs, etc)
/// Writing counterpart to `byteReadInt`
/// Byte counterpart to `bitWriteInt`
pub fn byteWriteInt(writer: *Writer, endian: Endian, comptime Int: type, int: Int) Writer.Error!void {
    if (noData(Int)) return;

    const U: type = @Int(.unsigned, @bitSizeOf(Int));
    const B: type = std.math.ByteAlignedInt(U);
    return writer.writeInt(B, @as(U, @bitCast(int)), endian);
}

/// Reads any integer from a regular reader
/// Returns an error on EOF
/// Also works with values which can be @bitCast-ed into an unsigned integer of the same width (floats, packed structs, etc)
/// Reading counterpart to `byteWriteInt`
/// Byte counterpart to `bitReadInt`
pub fn byteReadInt(reader: *Reader, endian: Endian, comptime Int: type) (Reader.Error || error{Corrupt})!Int {
    if (noData(Int)) return @as(Int, undefined);

    const U: type = @Int(.unsigned, @bitSizeOf(Int));
    const B: type = std.math.ByteAlignedInt(U);

    const b: B = try reader.takeInt(B, endian);

    if (@bitSizeOf(Int) == @bitSizeOf(B)) {
        return @bitCast(b);
    } else {
        return @bitCast(std.math.cast(U, b) orelse return error.Corrupt);
    }
}

/// Writes an enum to a regular writer
/// Writing counterpart to `byteReadEnum`
/// Byte counterpart to `bitWriteEnum`
pub fn byteWriteEnum(writer: *Writer, endian: Endian, comptime Enum: type, tag: Enum) Writer.Error!void {
    const TagInt: type = @typeInfo(Enum).@"enum".tag_type;
    return byteWriteInt(writer, endian, TagInt, @intFromEnum(tag));
}

/// Reads an enum from a regular writer
/// Returns an error on EOF
/// Returns an error on an invalid tag
/// Reading counterpart to `byteWriteEnum`
/// Byte counterpart to `bitReadEnum`
pub fn byteReadEnum(reader: *Reader, endian: Endian, comptime Enum: type) (Reader.Error || error{Corrupt})!Enum {
    const TagInt: type = @typeInfo(Enum).@"enum".tag_type;
    const tag_int: TagInt = try byteReadInt(reader, endian, TagInt);
    return std.enums.fromInt(Enum, tag_int) orelse error.Corrupt;
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2015-2020 Zig Contributors
// This file is part of [zig](https://ziglang.org/), which is MIT licensed.
// The MIT license requires this copyright notice to be included in all copies
// and substantial portions of the software.
