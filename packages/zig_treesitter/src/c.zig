//! Raw translated surface for the Tree-sitter C API.
//!
//! build.zig translates `tree_sitter/api.h` (including the Android NDK
//! translation workarounds) into the `tree_sitter_api` module.

pub const bindings = @import("tree_sitter_api");
