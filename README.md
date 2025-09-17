# zig-wav

Simple, efficient wav decoding + encoding in Zig.

![CI](https://github.com/veloscillator/zig-wav/actions/workflows/build.yml/badge.svg)


## Features

- Read and write wav files.
- Convert samples to desired type while reading to avoid extra steps.
- Focus on performance and flexibility.
- Fail gracefully on bad input.


## Usage

This fork of `zig-wav` requires zig 0.15.1.

Add `zig-wav` to your `build.zig.zon`:
```bash
zig fetch --save "git+https://github.com/ssteinbach/zig-wav.git"
```

Add to your `build.zig`:
```zig
    const wav_dep = b.dependency(
        "zig_wav",
        .{
            .target = options.target,
            .optimize = options.optimize,
        },
    ).module("wav");

    // ... to expose the import to the module
    my_module.addImport("wav", wav_dep);
```

See the unit tests for example code.

### Decoding

```zig
const std = @import("std");
const wav = @import("wav");

pub fn main(
) !void 
{
    var file = try std.fs.cwd().openFile("boom.wav", .{});
    defer file.close();

    var rbuf:[1024]u8 = undefined;
    var f_reader = file.reader(&rbuf);

    var wav_decoder = try wav.Decoder.init(&f_reader.interface);

    var data: [64]f32 = undefined;
    while (true) 
    {
        // Read samples as f32. Channels are interleaved.
        const samples_read = try wav_decoder.read_samples(f32, &data);

        // < ------ Do something with samples in data. ------ >

        if (samples_read < data.len) {
            break;
        }
    }
}
```

### Encoding

There are two ways to encode a file.  One presumes there is a pre-computed
buffer of samples up front, while the other does not have that restriction.

#### Pre Computed Buffer

Given an already full sample buffer,the `write_wav` function can be used to
serialize a sample buffer directly to a writer.

```zig
const std = @import("std");
const wav = @import("wav");

/// Generate mono wav file that plays 10 second sine wave.
pub fn main(
) !void 
{
    const SampleType = f32;

    // describe the wav data
    const sample_rate = 44100;
    const num_channels = 1;
    const duration_seconds = 10;
    const nsamples = (
        duration_seconds * sample_rate * num_channels
    );
    
    // generate the samples
    const sample_buffer:[nsamples]SampleType;

    wav.generate_sine(
        SampleType,
        @floatFromInt(sample_rate),
        sample_buffer,
    );

    // open a file handle for writing
    const tmpdir = std.testing.tmpDir(.{});
    var file = try tmpdir.dir.createFile(
        "givemeasine.wav",
        .{},
    );
    defer file.close();

    var buf:[1024]u8 = undefined;
    var f_writer = file.writer(&buf);

    // encode and write to the f_writer.interface
    try wav.write_wav(
        &f_writer.interface,
        // encoded format
        .i16,
        sample_rate,
        num_channels,
        // sample buffer format
        f32,
        sample_buffer,
    );

    try f_writer.interface.flush();
}
```

#### Encoder Interface

Alternatively, you can use the Encoder struct to serialize samples.

```zig
const std = @import("std");
const wav = @import("wav");

/// Generate mono wav file that plays 10 second sine wave.
pub fn main(
) !void 
{
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const alloc = gpa.allocator();

    const SampleType = f32;

    // describe the wav data
    const sample_rate = 44100;
    const num_channels = 1;
    const duration_seconds = 10;
    const nsamples = (
        duration_seconds * sample_rate * num_channels
    );

    var file = try std.fs.cwd().createFile("givemeasine.wav", .{});
    defer file.close();

    // generate the samples
    const sample_buffer = try alloc.alloc(SampleType, nsamples);
    defer alloc.free(sample_buffer);

    wav.generate_sine(
        SampleType,
        @floatFromInt(sample_rate),
        sample_buffer,
    );

    var buf:[1024]u8 = undefined;
    var f_writer = file.writer(&buf);

    // Encode samples as 16-bit PCM int.
    var encoder = try wav.Encoder(i16).init(
        sample_rate,
        num_channels,
    );
    // still need to write the header first, so that the offset is correct
    try encoder.write_header(&f_writer.interface, 0);
    // can call write_samples however many times you need to
    try encoder.write_samples(&f_writer.interface, SampleType, sample_buffer);
    try f_writer.interface.flush();

    // the header can be re-written later if the number of samples isn't
    // known before hand
    try f_writer.seekTo(0);
    try encoder.write_header(&f_writer.interface, nsamples);
    try f_writer.interface.flush();
}
```


## Demo

See `zig-soundio` for a playable demo (currently Window/macOS only):
```bash
git clone --recurse https://github.com/veloscillator/zig-soundio.git
cd zig-soundio
zig build demo-wav -- path/to/file.wav
```


## Future Work

- [ ] Handle `WAVFORMATEXTENSIBLE` format code https://msdn.microsoft.com/en-us/library/ms713497.aspx
- [ ] Handle 32-bit aligned i24.
- [ ] Add dithering option to deal with quantization error.
- [ ] Compile to big-endian target.
- [ ] Handle big-endian wav files.
- [ ] Encode/decode metadata via `LIST`, `INFO`, etc. chunks.
