//! Internal: One request and its response: an explicit state machine with an input half and an output half, the request body read on demand, the response written with backpressure, and Cancel.
//!
//! May import: handler, limits, memory, events. The rule is enforced by build.zig.
