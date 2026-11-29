//! QuickTime packet writer. Call serially. Video packets are tightly packed 24-bit RGB and
//! audio packets are little-endian signed 16-bit interleaved stereo PCM.
const std = @import("std");
const objc = @import("objc");
const Id = objc.objc.Id;
const send = objc.objc.msgSend;
const string = objc.foundation.String.stringWithUTF8String;
const Ref = *anyopaque;
const Writer = @This();

pub const Time = extern struct {
    value: i64,
    scale: i32,
    flags: u32 = 1,
    epoch: i64 = 0,
};
const Timing = extern struct { duration: Time, presentation: Time, decode: Time = .{ .value = 0, .scale = 0, .flags = 0 } };
const AudioDescription = extern struct {
    rate: f64,
    format: u32 = 0x6c70636d, // 'lpcm'
    flags: u32 = 12, // signed integer, packed
    packet_bytes: u32 = 4,
    packet_frames: u32 = 1,
    frame_bytes: u32 = 4,
    channels: u32 = 2,
    bits: u32 = 16,
    reserved: u32 = 0,
};

extern "objc" fn objc_getClass([*:0]const u8) *objc.objc.Class;
extern "CoreFoundation" fn CFRelease(Ref) void;
extern "CoreMedia" fn CMVideoFormatDescriptionCreate(?Ref, u32, i32, i32, ?Ref, *Ref) i32;
extern "CoreMedia" fn CMAudioFormatDescriptionCreate(?Ref, *const AudioDescription, usize, ?Ref, usize, ?Ref, ?Ref, *Ref) i32;
extern "CoreMedia" fn CMBlockBufferCreateWithMemoryBlock(?Ref, ?Ref, usize, ?Ref, ?Ref, usize, usize, u32, *Ref) i32;
extern "CoreMedia" fn CMBlockBufferReplaceDataBytes([*]const u8, Ref, usize, usize) i32;
extern "CoreMedia" fn CMSampleBufferCreateReady(?Ref, Ref, Ref, isize, isize, *const Timing, isize, *const usize, *Ref) i32;
extern "c" fn dispatch_semaphore_create(isize) ?Ref;
extern "c" fn dispatch_semaphore_signal(Ref) isize;
extern "c" fn dispatch_semaphore_wait(Ref, u64) isize;
extern "c" fn dispatch_release(Ref) void;
extern "c" fn usleep(u32) c_int;

asset: *Id,
video_input: *Id,
audio_input: *Id,
video_format: Ref,
audio_format: Ref,
rate: i32,

pub fn open(path: [:0]const u8, width: i32, height: i32, rate: i32, video_timescale: i32) !Writer {
    const url = send(objc_getClass("NSURL"), "fileURLWithPath:", *Id, .{string(path.ptr)});
    const asset = send(send(objc_getClass("AVAssetWriter"), "alloc", *Id, .{}), "initWithURL:fileType:error:", ?*Id, .{ url, string("com.apple.quicktime-movie"), @as(?Ref, null) }) orelse return error.MovieCreateFailed;
    errdefer asset.release();
    var vf: Ref = undefined;
    if (CMVideoFormatDescriptionCreate(null, 0x72617720, width, height, null, &vf) != 0) return error.InvalidVideoFormat;
    errdefer CFRelease(vf);
    var af: Ref = undefined;
    if (CMAudioFormatDescriptionCreate(null, &.{ .rate = @floatFromInt(rate) }, 0, null, 0, null, null, &af) != 0) return error.InvalidAudioFormat;
    errdefer CFRelease(af);
    const vi = try addInput(asset, "vide", vf);
    send(vi, "setMediaTimeScale:", void, .{video_timescale});
    send(asset, "setMovieTimeScale:", void, .{video_timescale});
    const ai = try addInput(asset, "soun", af);
    if (!send(asset, "startWriting", bool, .{})) return error.MovieStartFailed;
    send(asset, "startSessionAtSourceTime:", void, .{Time{ .value = 0, .scale = 1 }});
    return .{ .asset = asset, .video_input = vi, .audio_input = ai, .video_format = vf, .audio_format = af, .rate = rate };
}

fn addInput(asset: *Id, media: [:0]const u8, format: Ref) !*Id {
    const input = send(objc_getClass("AVAssetWriterInput"), "assetWriterInputWithMediaType:outputSettings:sourceFormatHint:", *Id, .{ string(media.ptr), @as(?Ref, null), format });
    send(input, "setExpectsMediaDataInRealTime:", void, .{true});
    if (!send(asset, "canAddInput:", bool, .{input})) return error.UnsupportedMovieTrack;
    send(asset, "addInput:", void, .{input});
    return input;
}

pub fn video(self: Writer, rgb: []const u8, at: Time, duration: Time) !void {
    try self.append(self.video_input, self.video_format, rgb, 1, .{ .duration = duration, .presentation = at });
}

pub fn audio(self: Writer, pcm: []const u8, first_sample: i64) !void {
    std.debug.assert(pcm.len % 4 == 0);
    if (pcm.len != 0) try self.append(self.audio_input, self.audio_format, pcm, pcm.len / 4, .{
        .duration = .{ .value = 1, .scale = self.rate },
        .presentation = .{ .value = first_sample, .scale = self.rate },
    });
}

fn append(self: Writer, input: *Id, format: Ref, data: []const u8, count: usize, timing: Timing) !void {
    for (0..2000) |_| {
        if (send(input, "isReadyForMoreMediaData", bool, .{})) break;
        if (send(self.asset, "status", isize, .{}) != 1) return error.MovieWriteFailed;
        _ = usleep(1000);
    } else {
        std.log.err("movie {s} track stalled at {d}/{d}", .{ if (input == self.video_input) "video" else "audio", timing.presentation.value, timing.presentation.scale });
        return error.MovieWriterStalled;
    }
    var block: Ref = undefined;
    if (CMBlockBufferCreateWithMemoryBlock(null, null, data.len, null, null, 0, data.len, 0, &block) != 0) return error.MovieBufferFailed;
    defer CFRelease(block);
    if (CMBlockBufferReplaceDataBytes(data.ptr, block, 0, data.len) != 0) return error.MovieBufferFailed;
    var sample: Ref = undefined;
    if (CMSampleBufferCreateReady(null, block, format, @intCast(count), 1, &timing, 1, &@as(usize, data.len / count), &sample) != 0) return error.MovieSampleFailed;
    defer CFRelease(sample);
    if (!send(input, "appendSampleBuffer:", bool, .{sample})) return error.MovieWriteFailed;
}

pub fn finish(self: Writer) !void {
    send(self.video_input, "markAsFinished", void, .{});
    send(self.audio_input, "markAsFinished", void, .{});
    const done = dispatch_semaphore_create(0) orelse return error.OutOfMemory;
    defer dispatch_release(done);
    var completion = objc.foundation.stackBlockLiteral(finished, done, null, null);
    send(self.asset, "finishWritingWithCompletionHandler:", void, .{completion.asBlock()});
    _ = dispatch_semaphore_wait(done, std.math.maxInt(u64));
    if (send(self.asset, "status", isize, .{}) != 2) return error.MovieFinishFailed;
}

fn finished(block: *objc.foundation.BlockLiteral(Ref)) callconv(.c) void {
    _ = dispatch_semaphore_signal(block.context);
}

pub fn deinit(self: Writer) void {
    if (send(self.asset, "status", isize, .{}) == 1) send(self.asset, "cancelWriting", void, .{});
    self.asset.release();
    CFRelease(self.video_format);
    CFRelease(self.audio_format);
}

pub fn pool() *Id {
    return send(objc_getClass("NSAutoreleasePool"), "new", *Id, .{});
}
