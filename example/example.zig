/// Pass this to ID3D11Device.CreateComputeShader.
const shader = @embedFile("shader.cso");

pub fn main() void {
    if (!std.mem.startsWith(u8, shader, "DXBC")) @panic("not a compiled shader");
    std.debug.print("the shader is {} bytes\n", .{shader.len});
}

const std = @import("std");
