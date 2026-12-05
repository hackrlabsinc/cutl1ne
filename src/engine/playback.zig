//! Scrubbing and playback. A decode thread renders whichever timeline frame was
//! asked for most recently, so fast scrubbing skips frames instead of queueing
//! them. During playback an SDL audio stream mixes the audio tracks on SDL's
//! audio thread; audio and picture start together and both follow the clock.
const std = @import("std");
const s = @import("chezui-sdl").c;
const compose = @import("../render/compose.zig");
const stream = @import("../media/stream.zig");

pub const Frame = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    /// The timeline frame these pixels show.
    t: i64,
};

const Request = struct { t: i64, width: u32, height: u32 };

pub const Engine = struct {
    allocator: std.mem.Allocator,
    mutex: *s.SDL_Mutex,
    wake: *s.SDL_Condition,
    thread: ?std.Thread = null,
    /// Posted to the event queue when a frame is ready.
    event: u32,

    // Shared with the decode thread, under `mutex`.
    request: ?Request = null,
    incoming: ?compose.Snapshot = null,
    quit: bool = false,
    buffers: [2][]u8 = .{ &.{}, &.{} },
    front: usize = 0,
    ready: ?Frame = null,

    // Audio. The callback runs on SDL's audio thread.
    audio_mutex: *s.SDL_Mutex,
    audio: ?*s.SDL_AudioStream = null,
    audio_snapshot: ?compose.Snapshot = null,
    audio_sources: compose.Sources,
    mix_buffer: []f32 = &.{},
    /// Timeline seconds of the next audio the callback will produce.
    audio_at: f64 = 0,

    // Playback state, owned by the UI thread.
    playing: bool = false,
    start_t: i64 = 0,
    start_ns: u64 = 0,
    rate: f64 = 24,
    /// Playback speed: negative plays in reverse, as J does, without sound.
    direction: f64 = 1,

    pub fn create(allocator: std.mem.Allocator, event: u32) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .mutex = s.SDL_CreateMutex() orelse return error.Sdl,
            .wake = s.SDL_CreateCondition() orelse return error.Sdl,
            .audio_mutex = s.SDL_CreateMutex() orelse return error.Sdl,
            .event = event,
            .audio_sources = compose.Sources.init(allocator),
        };
        self.thread = try std.Thread.spawn(.{}, decodeLoop, .{self});
        const spec = s.SDL_AudioSpec{ .format = s.SDL_AUDIO_F32, .channels = 2, .freq = stream.sample_rate };
        // Without an audio device, playback runs silently on the system clock.
        self.audio = s.SDL_OpenAudioDeviceStream(s.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, audioCallback, self);
        return self;
    }

    pub fn destroy(self: *Engine) void {
        if (self.audio) |a| s.SDL_DestroyAudioStream(a);
        s.SDL_LockMutex(self.mutex);
        self.quit = true;
        s.SDL_SignalCondition(self.wake);
        s.SDL_UnlockMutex(self.mutex);
        if (self.thread) |t| t.join();
        if (self.incoming) |*snap| snap.deinit();
        if (self.audio_snapshot) |*snap| snap.deinit();
        self.audio_sources.deinit();
        for (self.buffers) |b| self.allocator.free(b);
        self.allocator.free(self.mix_buffer);
        s.SDL_DestroyCondition(self.wake);
        s.SDL_DestroyMutex(self.mutex);
        s.SDL_DestroyMutex(self.audio_mutex);
        self.allocator.destroy(self);
    }

    /// Hands the engine a new version of the project. The engine takes `video`
    /// and `audio`, which must be separate copies.
    pub fn update(self: *Engine, video: compose.Snapshot, audio: compose.Snapshot) void {
        self.rate = @as(f64, @floatFromInt(video.rate.num)) / @as(f64, @floatFromInt(video.rate.den));
        s.SDL_LockMutex(self.mutex);
        if (self.incoming) |*old| old.deinit();
        self.incoming = video;
        s.SDL_SignalCondition(self.wake);
        s.SDL_UnlockMutex(self.mutex);
        s.SDL_LockMutex(self.audio_mutex);
        var old_snapshot = self.audio_snapshot;
        var old_sources: ?compose.Sources = null;
        // Readers are keyed by media index, so they carry over while the media list is unchanged.
        if (old_snapshot == null or !old_snapshot.?.sameMedia(&audio)) {
            old_sources = self.audio_sources;
            self.audio_sources = compose.Sources.init(self.allocator);
        }
        self.audio_snapshot = audio;
        s.SDL_UnlockMutex(self.audio_mutex);
        // Closing readers is slow, so it happens after the audio thread is free to continue.
        if (old_snapshot) |*snap| snap.deinit();
        if (old_sources) |*sources| sources.deinit();
    }

    /// Asks for frame `t` at `width` × `height`; replaces any earlier request.
    pub fn show(self: *Engine, t: i64, width: u32, height: u32) void {
        s.SDL_LockMutex(self.mutex);
        self.request = .{ .t = t, .width = width, .height = height };
        s.SDL_SignalCondition(self.wake);
        s.SDL_UnlockMutex(self.mutex);
    }

    /// Calls `use` with the newest rendered frame, if one arrived since the last call.
    pub fn take(self: *Engine, context: anytype, comptime use: fn (@TypeOf(context), Frame) void) void {
        s.SDL_LockMutex(self.mutex);
        defer s.SDL_UnlockMutex(self.mutex);
        if (self.ready) |frame| use(context, frame);
        self.ready = null;
    }

    fn decodeLoop(self: *Engine) void {
        var snapshot: ?compose.Snapshot = null;
        var sources = compose.Sources.init(self.allocator);
        defer {
            sources.deinit();
            if (snapshot) |*snap| snap.deinit();
        }
        while (true) {
            s.SDL_LockMutex(self.mutex);
            while (!self.quit and self.request == null and self.incoming == null) _ = s.SDL_WaitCondition(self.wake, self.mutex);
            if (self.quit) {
                s.SDL_UnlockMutex(self.mutex);
                return;
            }
            if (self.incoming) |fresh| {
                const same = if (snapshot) |*old| old.sameMedia(&fresh) else false;
                if (snapshot) |*old| old.deinit();
                snapshot = fresh;
                self.incoming = null;
                if (!same) {
                    sources.deinit();
                    sources = compose.Sources.init(self.allocator);
                }
            }
            const request = self.request;
            self.request = null;
            const back = 1 - self.front;
            s.SDL_UnlockMutex(self.mutex);

            const r = request orelse continue;
            const snap = &(snapshot orelse continue);
            const size = r.width * r.height * 4;
            if (self.buffers[back].len != size) {
                self.allocator.free(self.buffers[back]);
                self.buffers[back] = self.allocator.alloc(u8, size) catch &.{};
                if (self.buffers[back].len != size) continue;
            }
            _ = sources.frame(snap, r.t, r.width, r.height, self.buffers[back]);

            s.SDL_LockMutex(self.mutex);
            self.front = back;
            self.ready = .{ .pixels = self.buffers[back], .width = r.width, .height = r.height, .t = r.t };
            s.SDL_UnlockMutex(self.mutex);
            var event = std.mem.zeroes(s.SDL_Event);
            event.type = self.event;
            _ = s.SDL_PushEvent(&event);
        }
    }

    fn audioCallback(userdata: ?*anyopaque, audio: ?*s.SDL_AudioStream, additional: c_int, _: c_int) callconv(.c) void {
        const self: *Engine = @ptrCast(@alignCast(userdata));
        const frames: usize = @intCast(@divTrunc(additional, 8));
        if (frames == 0) return;
        s.SDL_LockMutex(self.audio_mutex);
        defer s.SDL_UnlockMutex(self.audio_mutex);
        if (self.mix_buffer.len < frames * 2) {
            self.allocator.free(self.mix_buffer);
            self.mix_buffer = self.allocator.alloc(f32, frames * 2) catch &.{};
            if (self.mix_buffer.len < frames * 2) return;
        }
        const out = self.mix_buffer[0 .. frames * 2];
        if (self.audio_snapshot) |*snap| self.audio_sources.mix(snap, self.audio_at, out) else @memset(out, 0);
        self.audio_at += @as(f64, @floatFromInt(frames)) / stream.sample_rate;
        _ = s.SDL_PutAudioStreamData(audio, out.ptr, @intCast(out.len * 4));
    }

    /// Starts playing from timeline frame `t` at speed `direction`: 2 plays twice as
    /// fast, and a negative speed plays backwards, without sound. Forward speeds
    /// other than 1 keep their sound, its pitch shifted as tape's would be.
    pub fn play(self: *Engine, t: i64, direction: f64) void {
        self.playing = true;
        self.start_t = t;
        self.start_ns = s.SDL_GetTicksNS();
        self.direction = direction;
        if (self.audio) |a| {
            s.SDL_LockMutex(self.audio_mutex);
            self.audio_at = @as(f64, @floatFromInt(t)) / self.rate;
            s.SDL_UnlockMutex(self.audio_mutex);
            _ = s.SDL_ClearAudioStream(a);
            if (direction > 0) {
                // The stream draws audio at this ratio, so `audio_at` keeps pace with the picture.
                _ = s.SDL_SetAudioStreamFrequencyRatio(a, @floatCast(direction));
                _ = s.SDL_ResumeAudioStreamDevice(a);
            } else _ = s.SDL_PauseAudioStreamDevice(a);
        }
    }

    pub fn pause(self: *Engine) void {
        self.playing = false;
        if (self.audio) |a| {
            _ = s.SDL_PauseAudioStreamDevice(a);
            _ = s.SDL_ClearAudioStream(a);
        }
    }

    /// The timeline frame playing now.
    pub fn position(self: *const Engine) i64 {
        const elapsed = @as(f64, @floatFromInt(s.SDL_GetTicksNS() - self.start_ns)) / std.time.ns_per_s;
        return self.start_t + @as(i64, @intFromFloat(@floor(elapsed * self.rate * self.direction)));
    }
};
