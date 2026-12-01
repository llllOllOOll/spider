//! Internal: the attributes a component that declares `...attrs` takes: those
//! of HTML, and the families of htmx, Alpine, data and accessibility. A name
//! that is none of them is a typo, not an attribute. `class` is left out: a
//! component that takes it declares it and says where it goes.

const std = @import("std");

/// Whether `name` is an attribute of HTML, or of one of the families.
pub fn isAttribute(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '@' or name[0] == ':') return name.len > 1;
    for (families) |prefix| {
        if (name.len > prefix.len and std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    }
    return isBoolean(name) or valued.has(name) or isEventHandler(name);
}

/// An attribute that is on by being there, whatever its value: given
/// `{ expr }`, it is written only when the value is true.
pub fn isBoolean(name: []const u8) bool {
    return boolean.has(name);
}

/// `onclick`, `onkeydown`: "on" and lowercase letters only, so that a
/// misspelled prop (`on_label`) is not one.
fn isEventHandler(name: []const u8) bool {
    if (name.len < 4 or !std.mem.startsWith(u8, name, "on")) return false;
    for (name) |c| if (!std.ascii.isLower(c)) return false;
    return true;
}

const families = [_][]const u8{ "hx-", "sse-", "ws-", "x-", "data-", "aria-" };

const Set = std.StaticStringMap(void);

const boolean = Set.initComptime(.{
    .{"allowfullscreen"}, .{"async"},    .{"autofocus"}, .{"autoplay"},   .{"checked"},
    .{"controls"},        .{"default"},  .{"defer"},     .{"disabled"},   .{"formnovalidate"},
    .{"hidden"},          .{"inert"},    .{"ismap"},     .{"itemscope"},  .{"loop"},
    .{"multiple"},        .{"muted"},    .{"nomodule"},  .{"novalidate"}, .{"open"},
    .{"playsinline"},     .{"readonly"}, .{"required"},  .{"reversed"},   .{"selected"},
});

const valued = Set.initComptime(.{
    .{"accept"},         .{"accept-charset"}, .{"accesskey"},           .{"action"},             .{"allow"},
    .{"alt"},            .{"as"},             .{"autocapitalize"},      .{"autocomplete"},       .{"autocorrect"},
    .{"charset"},        .{"cite"},           .{"cols"},                .{"colspan"},            .{"command"},
    .{"commandfor"},     .{"content"},        .{"contenteditable"},     .{"coords"},             .{"crossorigin"},
    .{"data"},           .{"datetime"},       .{"decoding"},            .{"dir"},                .{"dirname"},
    .{"download"},       .{"draggable"},      .{"enctype"},             .{"enterkeyhint"},       .{"fetchpriority"},
    .{"for"},            .{"form"},           .{"formaction"},          .{"formenctype"},        .{"formmethod"},
    .{"formtarget"},     .{"headers"},        .{"height"},              .{"high"},               .{"href"},
    .{"hreflang"},       .{"id"},             .{"imagesizes"},          .{"imagesrcset"},        .{"inputmode"},
    .{"integrity"},      .{"is"},             .{"itemid"},              .{"itemprop"},           .{"itemref"},
    .{"itemtype"},       .{"kind"},           .{"label"},               .{"lang"},               .{"list"},
    .{"loading"},        .{"low"},            .{"max"},                 .{"maxlength"},          .{"media"},
    .{"method"},         .{"min"},            .{"minlength"},           .{"name"},               .{"nonce"},
    .{"optimum"},        .{"part"},           .{"pattern"},             .{"ping"},               .{"placeholder"},
    .{"popover"},        .{"popovertarget"},  .{"popovertargetaction"}, .{"poster"},             .{"preload"},
    .{"referrerpolicy"}, .{"rel"},            .{"role"},                .{"rows"},               .{"rowspan"},
    .{"sandbox"},        .{"scope"},          .{"shape"},               .{"size"},               .{"sizes"},
    .{"span"},           .{"spellcheck"},     .{"src"},                 .{"srcdoc"},             .{"srclang"},
    .{"srcset"},         .{"start"},          .{"step"},                .{"style"},              .{"tabindex"},
    .{"target"},         .{"title"},          .{"translate"},           .{"type"},               .{"usemap"},
    .{"value"},          .{"width"},          .{"wrap"},                .{"writingsuggestions"},
});

const t = std.testing;

test "attributes of HTML, htmx, Alpine, data and accessibility" {
    for ([_][]const u8{
        "type",   "href",   "disabled", "hx-post",    "hx-on::after:request", "x-show",
        "@click", ":class", "data-id",  "aria-label", "onclick",              "sse-connect",
    }) |name| try t.expect(isAttribute(name));
}

test "a misspelled name, a class and a bare family are not attributes" {
    for ([_][]const u8{ "", "varaint", "class", "slot", "hx-", "@", ":", "data-", "on_label", "on", "hxpost" }) |name| {
        try t.expect(!isAttribute(name));
    }
}
