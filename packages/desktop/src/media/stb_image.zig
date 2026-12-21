const std = @import("std");

/// The three stb_image entry points Verde calls (vendor/stb_image.h); the
/// implementation is compiled from vendor/stb_image_impl.c.
const c = struct {
    extern "c" fn stbi_load(filename: [*:0]const u8, x: *c_int, y: *c_int, channels_in_file: *c_int, desired_channels: c_int) ?[*]u8;
    extern "c" fn stbi_load_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, channels_in_file: *c_int, desired_channels: c_int) ?[*]u8;
    extern "c" fn stbi_info_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, channels_in_file: *c_int) c_int;
    extern "c" fn stbi_image_free(retval_from_stbi_load: ?*anyopaque) void;
};

pub const LoadedImage = struct {
    pixels: [*]u8,
    width: i32,
    height: i32,
    channels: i32,

    pub fn deinit(self: LoadedImage) void {
        c.stbi_image_free(self.pixels);
    }
};

pub fn load(path: [:0]const u8) !LoadedImage {
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const pixels = c.stbi_load(path.ptr, &width, &height, &channels, 4) orelse return error.DecodeFailed;
    return .{
        .pixels = @ptrCast(pixels),
        .width = width,
        .height = height,
        .channels = 4,
    };
}

pub fn loadFromMemory(bytes: []const u8) !LoadedImage {
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    const pixels = c.stbi_load_from_memory(bytes.ptr, @intCast(bytes.len), &width, &height, &channels, 4) orelse return error.DecodeFailed;
    return .{
        .pixels = @ptrCast(pixels),
        .width = width,
        .height = height,
        .channels = 4,
    };
}

/// Width and height from the header alone; null when stb cannot decode it.
pub fn infoFromMemory(bytes: []const u8) ?[2]u32 {
    var width: c_int = 0;
    var height: c_int = 0;
    var channels: c_int = 0;
    if (c.stbi_info_from_memory(bytes.ptr, @intCast(bytes.len), &width, &height, &channels) == 0) return null;
    if (width <= 0 or height <= 0) return null;
    return .{ @intCast(width), @intCast(height) };
}
