//! An answer taken with Return or Tab lasts in memory until the app quits.
const std = @import("std");
const calc = @import("calc.zig");
const convert = @import("convert.zig");

pub const Last = struct { value: f64, unit: ?[]const u8 = null };
pub const Answer = union(enum) { value: f64, conversion: convert.Answer };
pub const Resolved = struct { text: []const u8, answer: Answer };
pub const text_max = 4096 + 128;

pub fn leads(text: []const u8) bool {
    const n = calc.opLen(text);
    if (n == 0) return false;
    const minus = text[0] == '-' or std.mem.startsWith(u8, text, "−");
    return !minus or (text.len > n and text[n] == ' ');
}

pub fn resolve(text: []const u8, last: Last, by: ?convert.Lookup, buf: []u8) ?Resolved {
    const n = calc.opLen(text);
    if (n > 0) {
        const value = calc.carry(last.value, text) orelse return null;
        var number: [64]u8 = undefined;
        const shown = calc.format(&number, last.value, true);
        const expr = std.fmt.bufPrint(buf, "{s} {s}", .{ shown, text }) catch return null;
        return .{ .text = expr, .answer = .{ .value = value } };
    }
    var exact: [48]u8 = undefined;
    const value = std.fmt.bufPrint(&exact, "({e})", .{last.value}) catch return null;
    var expanded: [text_max]u8 = undefined;
    if (substitute(&expanded, text, value)) |math| {
        if (calc.eval(math)) |v| {
            var number: [64]u8 = undefined;
            const shown = calc.format(&number, last.value, true);
            const expr = substitute(buf, text, shown) orelse return null;
            return .{ .text = expr, .answer = .{ .value = v } };
        }
        if (convert.answer(math, by)) |a| return .{ .text = text, .answer = .{ .conversion = a } };
        return null;
    }
    const unit = last.unit orelse return null;
    if (!std.ascii.startsWithIgnoreCase(text, "to ") and
        !std.ascii.startsWithIgnoreCase(text, "in ")) return null;
    const query = std.fmt.bufPrint(
        &expanded,
        "{s} {s} {s}",
        .{ value, unit, text },
    ) catch return null;
    const a = convert.answer(query, by) orelse return null;
    return .{ .text = text, .answer = .{ .conversion = a } };
}

fn ansAt(text: []const u8, i: usize) bool {
    if (text.len - i < 3 or !std.ascii.eqlIgnoreCase(text[i..][0..3], "ans")) return false;
    if (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_')) return false;
    return text.len == i + 3 or
        !(std.ascii.isAlphanumeric(text[i + 3]) or text[i + 3] == '_');
}

fn substitute(buf: []u8, text: []const u8, value: []const u8) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    var found = false;
    while (i < text.len) {
        if (ansAt(text, i)) {
            writer.writeAll(value) catch return null;
            i += 3;
            found = true;
        } else {
            writer.writeByte(text[i]) catch return null;
            i += 1;
        }
    }
    return if (found) writer.buffered() else null;
}

test "continuations use the exact answer and only substitute whole words" {
    const t = std.testing;
    var buf: [text_max]u8 = undefined;
    const third: Last = .{ .value = 1.0 / 3.0 };
    try t.expectApproxEqAbs(@as(f64, 1), resolve("* 3", third, null, &buf).?.answer.value, 1e-12);
    const ans = resolve("ans * 3", third, null, &buf).?.answer.value;
    try t.expectApproxEqAbs(@as(f64, 1), ans, 1e-12);
    const negative: Last = .{ .value = -5 };
    try t.expectEqual(@as(f64, 25), resolve("ans^2", negative, null, &buf).?.answer.value);
    try t.expectEqual(@as(f64, 25), resolve("^2", negative, null, &buf).?.answer.value);
    const last: Last = .{ .value = 50 };
    try t.expectEqual(@as(f64, 45), resolve("- 10%", last, null, &buf).?.answer.value);
    try t.expectEqualStrings("50 - 10%", resolve("- 10%", last, null, &buf).?.text);
    try t.expect(leads("- 5") and !leads("-5") and !leads("-2*2"));
    for ([_][]const u8{ "fans * 2", "answers * 2", "ans", "/0", "* safari" }) |q| {
        try t.expect(resolve(q, last, null, &buf) == null);
    }
    const cv = resolve("ans km to mi", .{ .value = 5 }, null, &buf).?.answer.conversion.unit;
    try t.expectApproxEqAbs(@as(f64, 3.1068559612), cv.value, 1e-9);
    const onward = resolve("to ft", .{ .value = cv.value, .unit = cv.to }, null, &buf).?;
    try t.expectApproxEqAbs(@as(f64, 16404.199475), onward.answer.conversion.unit.value, 1e-6);
    try t.expect(resolve("to kg", .{ .value = 5, .unit = "mi" }, null, &buf) == null);
}
