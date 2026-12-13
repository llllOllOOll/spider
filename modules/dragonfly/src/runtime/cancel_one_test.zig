//! Internal: the cancel-one-connection cases on std.Io.Threaded.
const std = @import("std");
const cases = @import("cancel_one_cases.zig");

test "canceling one connection's group leaves the others, and the canceled one closes in order" {
    try cases.cancelingOneLeavesTheOthers(std.testing.io);
}

test "a connection that ends alone leaves nothing to release in its group" {
    try cases.aTaskThatEndsAloneLeavesNothingToRelease(std.testing.io);
}

test "canceling from a task of its own does not hold the caller on a stubborn handler" {
    try cases.cancelingFromATaskOfItsOwnDoesNotHoldTheCaller(std.testing.io);
}

test "a cancelation between waits is seen at the next one" {
    try cases.aCancelationBetweenWaitsIsSeenAtTheNextOne(std.testing.io);
}
