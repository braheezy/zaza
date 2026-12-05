//! Cached 2× source texture. Changing viewport size or LCD profile only redraws the final pass.
const gpu = @import("mach").gpu;
const video = @import("libzaza").video;
const Pass = @This();

pipeline: *gpu.ComputePipeline,
compute_group: *gpu.BindGroup,
display_group: *gpu.BindGroup,
valid: bool = false,

pub fn init(device: *gpu.Device, source: *gpu.Texture, display_layout: *gpu.BindGroupLayout) Pass {
    const texture = device.createTexture(&.{
        .size = .{ .width = 2 * video.width, .height = 2 * video.height },
        .format = .rgba8_unorm,
        .usage = .{ .storage_binding = true, .texture_binding = true },
    });
    defer texture.release();
    const output = texture.createView(&.{});
    defer output.release();
    const input = source.createView(&.{});
    defer input.release();
    const compute_layout = device.createBindGroupLayout(&gpu.BindGroupLayout.Descriptor.init(.{
        .entries = &.{
            gpu.BindGroupLayout.Entry.initTexture(0, .{ .compute = true }, .float, .dimension_2d, false),
            gpu.BindGroupLayout.Entry.initStorageTexture(1, .{ .compute = true }, .write_only, .rgba8_unorm, .dimension_2d),
        },
    }));
    defer compute_layout.release();
    const layout = device.createPipelineLayout(&gpu.PipelineLayout.Descriptor.init(.{ .bind_group_layouts = &.{compute_layout} }));
    defer layout.release();
    const shader = device.createShaderModuleWGSL("mmpx.wgsl", @embedFile("mmpx.wgsl"));
    defer shader.release();
    return .{
        .pipeline = device.createComputePipeline(&.{ .layout = layout, .compute = .{ .module = shader, .entry_point = "magnify" } }),
        .compute_group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
            .layout = compute_layout,
            .entries = &.{ gpu.BindGroup.Entry.initTextureView(0, input), gpu.BindGroup.Entry.initTextureView(1, output) },
        })),
        .display_group = device.createBindGroup(&gpu.BindGroup.Descriptor.init(.{
            .layout = display_layout,
            .entries = &.{gpu.BindGroup.Entry.initTextureView(0, output)},
        })),
    };
}

pub fn prepare(self: *Pass, encoder: *gpu.CommandEncoder) *gpu.BindGroup {
    if (!self.valid) {
        const pass = encoder.beginComputePass(null);
        defer pass.release();
        pass.setPipeline(self.pipeline);
        pass.setBindGroup(0, self.compute_group, null);
        pass.dispatchWorkgroups(@divExact(video.width, 8), @divExact(video.height, 8), 1);
        pass.end();
        self.valid = true;
    }
    return self.display_group;
}

pub fn deinit(self: Pass) void {
    self.compute_group.release();
    self.display_group.release();
    self.pipeline.release();
}
