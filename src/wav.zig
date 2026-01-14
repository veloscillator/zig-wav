const std = @import("std");
const builtin = @import("builtin");
const sample = @import("sample.zig");
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const bad_type = "sample type must be u8, i16, i24, or f32";

fn readFloat(comptime T: type, reader: *std.Io.Reader) !T {
    var f: T = undefined;
    try reader.readSliceAll(std.mem.asBytes(&f));
    return f;
}

const FormatCode = enum(u16) {
    pcm = 1,
    ieee_float = 3,
    alaw = 6,
    mulaw = 7,
    extensible = 0xFFFE,
    _,
};

const FormatChunk = packed struct {
    code: FormatCode,
    channels: u16,
    sample_rate: u32,
    bytes_per_second: u32,
    block_align: u16,
    bits: u16,

    fn parse(reader: *std.Io.Reader, chunk_size: usize) !FormatChunk {
        if (chunk_size < @sizeOf(FormatChunk)) {
            return error.InvalidSize;
        }
        const fmt = try reader.takeStruct(FormatChunk, .little);
        if (chunk_size > @sizeOf(FormatChunk)) {
            try reader.discardAll(chunk_size - @sizeOf(FormatChunk));
        }
        return fmt;
    }

    fn validate(self: FormatChunk) !void {
        switch (self.code) {
            .pcm, .ieee_float, .extensible => {},
            else => {
                std.log.debug("unsupported format code {x}", .{@intFromEnum(self.code)});
                return error.Unsupported;
            },
        }
        if (self.channels == 0) {
            return error.InvalidValue;
        }
        switch (self.bits) {
            0 => return error.InvalidValue,
            8, 16, 24, 32 => {},
            else => {
                std.log.debug("unsupported bits per sample {}", .{self.bits});
                return error.Unsupported;
            },
        }
        if (self.bytes_per_second != self.bits / 8 * self.sample_rate * self.channels) {
            std.log.debug("invalid bytes_per_second", .{});
            return error.InvalidValue;
        }
    }
};

/// Loads wav file from stream. Read and convert samples to a desired type.
pub const Decoder = struct {
    const Self = @This();

    const Error = std.Io.Reader.Error || error{ InvalidFileType, InvalidArgument, InvalidSize, InvalidValue, Overflow, Unsupported };

    reader: *std.Io.Reader,
    fmt: FormatChunk,
    data_start: usize,
    data_size: usize,
    data_pos: usize = 0,

    pub fn sampleRate(self: *const Self) usize {
        return self.fmt.sample_rate;
    }

    pub fn channels(self: *const Self) usize {
        return self.fmt.channels;
    }

    pub fn bits(self: *const Self) usize {
        return self.fmt.bits;
    }

    /// Number of samples remaining.
    pub fn remaining(self: *const Self) usize {
        const sample_size = self.bits() / 8;
        const bytes_remaining = self.data_size - self.data_pos;

        std.debug.assert(bytes_remaining % sample_size == 0);
        return bytes_remaining / sample_size;
    }

    /// Parse and validate headers/metadata. Prepare to read samples.
    fn init(reader: *std.Io.Reader) Error!Self {
        comptime std.debug.assert(builtin.target.cpu.arch.endian() == .little);
        var data_start: usize = 0;

        var chunk_id = try reader.takeArray(4);
        data_start += 4;
        if (!std.mem.eql(u8, "RIFF", chunk_id)) {
            std.log.debug("not a RIFF file", .{});
            return error.InvalidFileType;
        }
        const total_size = try std.math.add(u32, try reader.takeInt(u32, .little), 8);
        data_start += 4;

        chunk_id = try reader.takeArray(4);
        data_start += 4;
        if (!std.mem.eql(u8, "WAVE", chunk_id)) {
            std.log.debug("not a WAVE file", .{});
            return error.InvalidFileType;
        }

        // Iterate through chunks. Require fmt and data.
        var fmt: ?FormatChunk = null;
        var data_size: usize = 0; // Bytes in data chunk.
        var chunk_size: usize = 0;
        while (true) {
            chunk_id = try reader.takeArray(4);
            data_start += 4;
            chunk_size = try reader.takeInt(u32, .little);
            data_start += 4;

            if (std.mem.eql(u8, "fmt ", chunk_id)) {
                fmt = try FormatChunk.parse(reader, chunk_size);
                try fmt.?.validate();
                data_start += chunk_size;

                // TODO Support 32-bit aligned i24 blocks.
                const bytes_per_sample = fmt.?.block_align / fmt.?.channels;
                if (bytes_per_sample * 8 != fmt.?.bits) {
                    return error.Unsupported;
                }
            } else if (std.mem.eql(u8, "data", chunk_id)) {
                // Expect data chunk to be last.
                data_size = chunk_size;
                break;
            } else {
                std.log.info("skipping unrecognized chunk {s}", .{chunk_id.*});
                try reader.discardAll(chunk_size);
                data_start += chunk_size;
            }
        }

        if (fmt == null) {
            std.log.debug("no fmt chunk present", .{});
            return error.InvalidFileType;
        }

        std.log.info(
            "{}(bits={}) sample_rate={} channels={} size=0x{x}",
            .{ fmt.?.code, fmt.?.bits, fmt.?.sample_rate, fmt.?.channels, total_size },
        );

        if (data_start + data_size > total_size) {
            return error.InvalidSize;
        }
        if (data_size % (fmt.?.channels * fmt.?.bits / 8) != 0) {
            return error.InvalidSize;
        }

        return .{
            .reader = reader,
            .fmt = fmt.?,
            .data_start = data_start,
            .data_size = data_size,
        };
    }

    /// Read samples from stream and converts to type T. Supports PCM encoded ints and IEEE float.
    /// Multi-channel samples are interleaved: samples for time `t` for all channels are written to
    /// `t * channels`. Thus, `buf.len` must be evenly divisible by `channels`.
    ///
    /// Errors:
    ///     InvalidArgument - `buf.len` not evenly divisible `channels`.
    ///
    /// Returns: number of bytes read. 0 indicates end of stream.
    pub fn read(self: *Self, comptime T: type, buf: []T) Error!usize {
        return switch (self.fmt.code) {
            .pcm => switch (self.fmt.bits) {
                8 => self.readInternal(u8, T, buf),
                16 => self.readInternal(i16, T, buf),
                24 => self.readInternal(i24, T, buf),
                32 => self.readInternal(i32, T, buf),
                else => std.debug.panic("invalid decoder state, unexpected fmt bits {}", .{self.fmt.bits}),
            },
            .ieee_float => self.readInternal(f32, T, buf),
            else => std.debug.panic("invalid decoder state, unexpected fmt code {}", .{@intFromEnum(self.fmt.code)}),
        };
    }

    fn readInternal(self: *Self, comptime S: type, comptime T: type, buf: []T) Error!usize {
        const limit = @min(buf.len, self.remaining());
        self.data_pos += limit * (self.fmt.bits / 8);
        var i: usize = 0;
        while (i < limit) : (i += 1) {
            buf[i] = sample.convert(
                T,
                // Propagate EndOfStream error on truncation.
                switch (@typeInfo(S)) {
                    .float => try readFloat(S, self.reader),
                    .int => try self.reader.takeInt(S, .little),
                    else => @compileError(bad_type),
                },
            );
        }
        return i;
    }
};

pub fn decoder(reader: *std.Io.Reader) !Decoder {
    return Decoder.init(reader);
}

/// Encode audio samples to wav file. Must call `finalize()` once complete. Samples will be encoded
/// with type T (PCM int or IEEE float).
pub fn Encoder(
    comptime T: type,
    comptime SeekableContext: type,
    comptime seekTo: fn (context: *SeekableContext, pos: u64) anyerror!void,
) type {
    return struct {
        const Self = @This();

        const Error = std.Io.Writer.Error || error{ SeekError, InvalidArgument, Overflow };

        writer: *std.Io.Writer,
        seekable_context: SeekableContext,

        fmt: FormatChunk,
        data_size: usize = 0,

        pub fn init(
            writer: *std.Io.Writer,
            seekable_context: SeekableContext,
            sample_rate: usize,
            channels: usize,
        ) Error!Self {
            const bits = switch (T) {
                u8 => 8,
                i16 => 16,
                i24 => 24,
                f32 => 32,
                else => @compileError(bad_type),
            };

            if (sample_rate == 0 or sample_rate > std.math.maxInt(u32)) {
                std.log.debug("invalid sample_rate {}", .{sample_rate});
                return error.InvalidArgument;
            }
            if (channels == 0 or channels > std.math.maxInt(u16)) {
                std.log.debug("invalid channels {}", .{channels});
                return error.InvalidArgument;
            }
            const bytes_per_second = sample_rate * channels * bits / 8;
            if (bytes_per_second > std.math.maxInt(u32)) {
                std.log.debug("bytes_per_second, {}, too large", .{bytes_per_second});
                return error.InvalidArgument;
            }

            var self = Self{
                .writer = writer,
                .seekable_context = seekable_context,
                .fmt = .{
                    .code = switch (T) {
                        u8, i16, i24 => .pcm,
                        f32 => .ieee_float,
                        else => @compileError(bad_type),
                    },
                    .channels = @intCast(channels),
                    .sample_rate = @intCast(sample_rate),
                    .bytes_per_second = @intCast(bytes_per_second),
                    .block_align = @intCast(channels * bits / 8),
                    .bits = @intCast(bits),
                },
            };

            try self.writeHeader();
            return self;
        }

        /// Write samples of type S to stream after converting to type T. Supports PCM encoded ints and
        /// IEEE float. Multi-channel samples must be interleaved: samples for time `t` for all channels
        /// are written to `t * channels`.
        pub fn write(self: *Self, comptime S: type, buf: []const S) Error!void {
            switch (T) {
                u8,
                i16,
                i24,
                => {
                    for (buf) |x| {
                        try self.writer.writeInt(T, sample.convert(T, x), .little);
                        self.data_size += @bitSizeOf(T) / 8;
                    }
                },
                f32 => {
                    for (buf) |x| {
                        const f: f32 = sample.convert(f32, x);
                        try self.writer.writeAll(std.mem.asBytes(&f));
                        self.data_size += @bitSizeOf(T) / 8;
                    }
                },
                else => @compileError(bad_type),
            }
        }

        fn writeHeader(self: *Self) Error!void {
            // Size of RIFF header + fmt id/size + fmt chunk + data id/size.
            const header_size: usize = 12 + 8 + @sizeOf(@TypeOf(self.fmt)) + 8;

            if (header_size + self.data_size > std.math.maxInt(u32)) {
                return error.Overflow;
            }

            try self.writer.writeAll("RIFF");
            try self.writer.writeInt(u32, @intCast(header_size + self.data_size), .little); // Overwritten by finalize().
            try self.writer.writeAll("WAVE");

            try self.writer.writeAll("fmt ");
            try self.writer.writeInt(u32, @sizeOf(@TypeOf(self.fmt)), .little);
            try self.writer.writeStruct(self.fmt, .little);

            try self.writer.writeAll("data");
            try self.writer.writeInt(u32, @intCast(self.data_size), .little);
        }

        /// Must be called once writing is complete. Writes total size to file header.
        pub fn finalize(self: *Self) Error!void {
            seekTo(&self.seekable_context, 0) catch {
                return error.SeekError;
            };
            try self.writeHeader();
        }
    };
}

pub fn encoder(
    comptime T: type,
    comptime SeekableContext: type,
    comptime seekTo: fn (context: *SeekableContext, pos: u64) anyerror!void,
    writer: *std.Io.Writer,
    seekable_context: SeekableContext,
    sample_rate: usize,
    channels: usize,
) !Encoder(T, @TypeOf(seekable_context), seekTo) {
    return Encoder(T, @TypeOf(seekable_context), seekTo)
        .init(writer, seekable_context, sample_rate, channels);
}

test "pcm(bits=8) sample_rate=22050 channels=1" {
    var file = try std.fs.cwd().openFile("test/pcm8_22050_mono.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 22050), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 1), wav_decoder.channels());
    try expectEqual(@as(usize, 8), wav_decoder.bits());
    try expectEqual(@as(usize, 104676), wav_decoder.remaining());

    var buf: [64]f32 = undefined;
    while (true) {
        if (try wav_decoder.read(f32, &buf) < buf.len) {
            break;
        }
    }
}

test "pcm(bits=16) sample_rate=44100 channels=2" {
    const data_len: usize = 312542;

    var file = try std.fs.cwd().openFile("test/pcm16_44100_stereo.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 44100), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 2), wav_decoder.channels());
    try expectEqual(@as(usize, data_len), wav_decoder.remaining());

    const buf = try std.testing.allocator.alloc(i16, data_len);
    defer std.testing.allocator.free(buf);

    try expectEqual(data_len, try wav_decoder.read(i16, buf));
    try expectEqual(@as(usize, 0), try wav_decoder.read(i16, buf));
    try expectEqual(@as(usize, 0), wav_decoder.remaining());
}

test "pcm(bits=24) sample_rate=48000 channels=1" {
    var file = try std.fs.cwd().openFile("test/pcm24_48000_mono.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 48000), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 1), wav_decoder.channels());
    try expectEqual(@as(usize, 24), wav_decoder.bits());
    try expectEqual(@as(usize, 508800), wav_decoder.remaining());

    var buf: [1]f32 = undefined;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        try expectEqual(@as(usize, 1), try wav_decoder.read(f32, &buf));
    }
    try expectEqual(@as(usize, 507800), wav_decoder.remaining());

    while (true) {
        const samples_read = try wav_decoder.read(f32, &buf);
        if (samples_read == 0) {
            break;
        }
        try expectEqual(@as(usize, 1), samples_read);
    }
}

test "pcm(bits=24) sample_rate=44100 channels=2" {
    var file = try std.fs.cwd().openFile("test/pcm24_44100_stereo.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 44100), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 2), wav_decoder.channels());
    try expectEqual(@as(usize, 24), wav_decoder.bits());
    try expectEqual(@as(usize, 157952), wav_decoder.remaining());

    var buf: [1]f32 = undefined;
    while (true) {
        const samples_read = try wav_decoder.read(f32, &buf);
        if (samples_read == 0) {
            break;
        }
        try expectEqual(@as(usize, 1), samples_read);
    }
}

test "ieee_float(bits=32) sample_rate=48000 channels=2" {
    var file = try std.fs.cwd().openFile("test/float32_48000_stereo.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 48000), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 2), wav_decoder.channels());
    try expectEqual(@as(usize, 32), wav_decoder.bits());
    try expectEqual(@as(usize, 592342), wav_decoder.remaining());

    var buf: [64]f32 = undefined;
    while (true) {
        if (try wav_decoder.read(f32, &buf) < buf.len) {
            break;
        }
    }
}

test "ieee_float(bits=32) sample_rate=96000 channels=2" {
    var file = try std.fs.cwd().openFile("test/float32_96000_stereo.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    try expectEqual(@as(usize, 96000), wav_decoder.sampleRate());
    try expectEqual(@as(usize, 2), wav_decoder.channels());
    try expectEqual(@as(usize, 32), wav_decoder.bits());
    try expectEqual(@as(usize, 67744), wav_decoder.remaining());

    var buf: [64]f32 = undefined;
    while (true) {
        if (try wav_decoder.read(f32, &buf) < buf.len) {
            break;
        }
    }

    try expectEqual(@as(usize, 0), wav_decoder.remaining());
}

test "error truncated" {
    var file = try std.fs.cwd().openFile("test/error-trunc.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);
    var buf: [3000]f32 = undefined;
    try expectError(error.EndOfStream, wav_decoder.read(f32, &buf));
}

test "error data_size too big" {
    var file = try std.fs.cwd().openFile("test/error-data_size1.wav", .{});
    defer file.close();

    var reader_buf: [1024]u8 = undefined;
    var reader = file.reader(&reader_buf);
    var wav_decoder = try decoder(&reader.interface);

    var buf: [1]u8 = undefined;
    var i: usize = 0;
    while (i < 44100) : (i += 1) {
        try expectEqual(@as(usize, 1), try wav_decoder.read(u8, &buf));
    }
    try expectError(error.EndOfStream, wav_decoder.read(u8, &buf));
}

pub fn fixedSeek(context: **std.Io.Writer, pos: u64) anyerror!void {
    context.*.end = pos;
}

fn testEncodeDecode(comptime T: type, comptime sample_rate: usize) !void {
    const twopi = std.math.pi * 2.0;
    const freq = 440.0;
    const secs = 3;
    const increment = freq / @as(f32, @floatFromInt(sample_rate)) * twopi;

    const buf = try std.testing.allocator.alloc(u8, sample_rate * @bitSizeOf(T) / 8 * (secs + 1));
    defer std.testing.allocator.free(buf);

    var writer = std.Io.Writer.fixed(buf);
    var wav_encoder = try encoder(T, *std.Io.Writer, fixedSeek, &writer, &writer, sample_rate, 1);

    var phase: f32 = 0.0;
    var i: usize = 0;
    while (i < secs * sample_rate) : (i += 1) {
        try wav_encoder.write(f32, &.{std.math.sin(phase)});
        phase += increment;
    }

    try wav_encoder.finalize();

    var reader = std.Io.Reader.fixed(buf);
    var wav_decoder = try decoder(&reader);
    try expectEqual(sample_rate, wav_decoder.sampleRate());
    try expectEqual(@as(usize, 1), wav_decoder.channels());
    try expectEqual(secs * sample_rate, wav_decoder.remaining());

    phase = 0.0;
    i = 0;
    while (i < secs * sample_rate) : (i += 1) {
        var value: [1]f32 = undefined;
        try expectEqual(try wav_decoder.read(f32, &value), 1);
        try std.testing.expectApproxEqAbs(std.math.sin(phase), value[0], 0.0001);
        phase += increment;
    }

    try expectEqual(@as(usize, 0), wav_decoder.remaining());
}

test "encode-decode sine" {
    try testEncodeDecode(f32, 44100);
    try testEncodeDecode(i24, 48000);
    try testEncodeDecode(i16, 44100);
}
