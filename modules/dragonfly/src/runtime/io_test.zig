//! Internal: the cancel-one-connection cases on the runtime of test_io
//! (`zig build test` builds this file as a module of its own: see
//! build.zig).
const cases = @import("cancel_one_cases.zig");
const test_io = @import("test_io");

test "canceling one connection's group leaves the others, and the canceled one closes in order" {
    try cases.cancelingOneLeavesTheOthers(test_io.io());
}

test "a connection that ends alone leaves nothing to release in its group" {
    try cases.aTaskThatEndsAloneLeavesNothingToRelease(test_io.io());
}

test "canceling from a task of its own does not hold the caller on a stubborn handler" {
    try cases.cancelingFromATaskOfItsOwnDoesNotHoldTheCaller(test_io.io());
}

test "a cancelation between waits is seen at the next one" {
    try cases.aCancelationBetweenWaitsIsSeenAtTheNextOne(test_io.io());
}
