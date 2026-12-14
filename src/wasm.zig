//! Pure WebAssembly runtime subsystem facade (decode, validate, exec, native
//! baseline, types, SIMD, atomics). Kept independent of the JS interpreter so
//! focused Wasm unit tests and probes compile without linking the full JS VM.

pub const types = @import("wasm/types.zig");
pub const decode = @import("wasm/decode.zig");
pub const validate = @import("wasm/validate.zig");
pub const simd = @import("wasm/simd.zig");
pub const atomic = @import("wasm/atomic.zig");
pub const exec = @import("wasm/exec.zig");
pub const baseline = @import("wasm/baseline.zig");
pub const baseline_x86_64 = @import("wasm/baseline_x86_64.zig");
pub const optimize_x86_64 = @import("wasm/optimize_x86_64.zig");
pub const aot = @import("wasm/aot.zig");
pub const fuzz = @import("wasm/fuzz.zig");
pub const soak = @import("wasm/soak.zig");

test {
    _ = types;
    _ = decode;
    _ = validate;
    _ = exec;
    _ = baseline;
    _ = baseline_x86_64;
    _ = optimize_x86_64;
    _ = aot;
    _ = fuzz;
    _ = soak;
}
