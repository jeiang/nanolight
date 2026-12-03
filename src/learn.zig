//! Local query choices and recent use; lifetime counts remain the sync record's own.
const std = @import("std");
const search = @import("search.zig");

pub const half_life: i64 = 14 * std.time.s_per_day;
const most: f64 = 32;
const max_recent = @import("launch_counts.zig").max;
const max_picks = 64;
const query_max = 24;
const path_max = 4096;
// Six bytes per escaped byte, plus room for JSON fields and timestamps.
const record_max = 6 * (max_recent * path_max + max_picks * (query_max + path_max)) +
    128 * (max_recent + max_picks);
pub const learned: i32 = 300;

fn uses(warm: i64, now: i64) f64 {
    if (warm <= 0) return 0;
    const elapsed: f64 = @floatFromInt(warm -| now);
    return @min(std.math.exp2(elapsed / @as(f64, @floatFromInt(half_life))), most);
}

fn at(n: f64, now: i64) i64 {
    if (n <= 0) return 0;
    const offset = std.math.log2(@min(n, most)) * @as(f64, @floatFromInt(half_life));
    return @max(1, now +| @as(i64, @intFromFloat(@round(offset))));
}

const Pick = struct { query: []const u8, path: []const u8 };
const Recent = struct { path: []const u8, warm: i64 };
const Record = struct { picks: []const Pick = &.{}, recent: []const Recent = &.{} };

pub const Learning = struct {
    recent: std.StringArrayHashMapUnmanaged(i64) = .empty,
    picks: std.ArrayList(Pick) = .empty,

    pub fn deinit(l: *Learning, gpa: std.mem.Allocator) void {
        for (l.recent.keys()) |path| gpa.free(path);
        l.recent.deinit(gpa);
        for (l.picks.items) |pick| {
            gpa.free(pick.query);
            gpa.free(pick.path);
        }
        l.picks.deinit(gpa);
        l.* = .{};
    }

    pub fn warm(l: *const Learning, path: []const u8, count: u16, now: i64) i64 {
        return l.recent.get(path) orelse at(@floatFromInt(count), now);
    }

    pub fn boost(l: *const Learning, path: []const u8, count: u16, now: i64) i32 {
        const w = l.recent.get(path) orelse return search.lift(count);
        return @intFromFloat(@min(@round(uses(w, now) * 25), 250));
    }

    pub fn seed(
        l: *Learning,
        gpa: std.mem.Allocator,
        path: []const u8,
        count: u16,
        now: i64,
    ) void {
        if (count > 0 and !l.recent.contains(path))
            l.keep(gpa, path, at(@floatFromInt(count), now));
    }

    pub fn opened(l: *Learning, gpa: std.mem.Allocator, path: []const u8, now: i64) void {
        l.keep(gpa, path, at(uses(l.recent.get(path) orelse 0, now) + 1, now));
    }

    fn keep(l: *Learning, gpa: std.mem.Allocator, path: []const u8, value: i64) void {
        if (!valid(path, path_max)) return;
        if (l.recent.getPtr(path)) |v| {
            v.* = value;
            return;
        }
        // best effort: a new ranking hint may go unrecorded on allocation failure.
        const owned = gpa.dupe(u8, path) catch return;
        l.recent.ensureUnusedCapacity(gpa, 1) catch {
            gpa.free(owned);
            return;
        };
        if (l.recent.count() == max_recent) {
            var oldest: usize = 0;
            for (l.recent.values(), 0..) |w, i| if (w < l.recent.values()[oldest]) {
                oldest = i;
            };
            gpa.free(l.recent.keys()[oldest]);
            l.recent.swapRemoveAt(oldest);
        }
        l.recent.putAssumeCapacity(owned, value);
    }

    pub fn teach(l: *Learning, gpa: std.mem.Allocator, query: []const u8, path: []const u8) void {
        const text = std.mem.trim(u8, query, " \t\r\n");
        if (!valid(text, query_max) or !valid(path, path_max)) return;
        // best effort: keep the existing choice if either copy cannot be allocated.
        const q = std.ascii.allocLowerString(gpa, text) catch return;
        const p = gpa.dupe(u8, path) catch {
            gpa.free(q);
            return;
        };
        l.picks.ensureUnusedCapacity(gpa, 1) catch {
            gpa.free(q);
            gpa.free(p);
            return;
        };
        for (l.picks.items, 0..) |pick, i| if (std.mem.eql(u8, pick.query, q)) {
            l.drop(gpa, i);
            break;
        };
        if (l.picks.items.len == max_picks) l.drop(gpa, 0);
        l.picks.appendAssumeCapacity(.{ .query = q, .path = p });
    }

    fn drop(l: *Learning, gpa: std.mem.Allocator, i: usize) void {
        const pick = l.picks.orderedRemove(i);
        gpa.free(pick.query);
        gpa.free(pick.path);
    }

    pub fn chosen(l: *const Learning, query: []const u8) ?[]const u8 {
        var latest: ?[]const u8 = null;
        const text = std.mem.trim(u8, query, " \t\r\n");
        if (!valid(text, query_max)) return null;
        for (l.picks.items) |pick| {
            if (std.ascii.eqlIgnoreCase(pick.query, text)) return pick.path;
            if (std.ascii.startsWithIgnoreCase(pick.query, text)) latest = pick.path;
        }
        return latest;
    }

    pub fn encode(l: *const Learning, gpa: std.mem.Allocator) ?[]u8 {
        var recent: [max_recent]Recent = undefined;
        for (l.recent.keys(), l.recent.values(), 0..) |path, w, i|
            recent[i] = .{ .path = path, .warm = w };
        // best effort: keep the persisted record intact if encoding runs out of memory.
        return std.json.Stringify.valueAlloc(gpa, Record{
            .picks = l.picks.items,
            .recent = recent[0..l.recent.count()],
        }, .{}) catch null;
    }

    pub fn parse(l: *Learning, gpa: std.mem.Allocator, text: []const u8, now: i64) void {
        if (text.len > record_max) return;
        const parsed = std.json.parseFromSlice(Record, gpa, text, .{}) catch return;
        defer parsed.deinit();
        for (parsed.value.recent) |r| {
            if (r.warm <= 0) continue;
            l.keep(gpa, r.path, @min(r.warm, at(most, now)));
        }
        for (parsed.value.picks) |p| l.teach(gpa, p.query, p.path);
    }
};

fn valid(text: []const u8, max: usize) bool {
    if (text.len == 0 or text.len > max) return false;
    for (text) |ch| if (ch < ' ' or ch == 127) return false;
    return std.unicode.utf8ValidateSlice(text);
}

test "local learning persists by path, rejects malformed data and bounds untrusted records" {
    const t = std.testing;
    const now: i64 = 1_800_000_000;
    var l: Learning = .{};
    defer l.deinit(t.allocator);
    l.opened(t.allocator, "/Calendar", now - 60 * std.time.s_per_day);
    const old = l.boost("/Calendar", 0, now);
    l.opened(t.allocator, "/Calendar", now);
    try t.expect(l.boost("/Calendar", 0, now) > old);
    l.teach(t.allocator, " Ca ", "/Calendar");
    try t.expectEqualStrings("/Calendar", l.chosen("c").?);
    try t.expect(l.chosen("calc") == null);
    const encoded = l.encode(t.allocator).?;
    defer t.allocator.free(encoded);
    var copy: Learning = .{};
    defer copy.deinit(t.allocator);
    copy.parse(t.allocator, encoded, now);
    try t.expectEqualStrings("/Calendar", copy.chosen("CA").?);
    try t.expectEqual(l.boost("/Calendar", 0, now), copy.boost("/Calendar", 0, now));
    copy.parse(t.allocator, "{not json}", now);
    try t.expectEqualStrings("/Calendar", copy.chosen("ca").?);
    var key: [32]u8 = undefined;
    for (0..max_recent + 5) |i| {
        const path = try std.fmt.bufPrint(&key, "/{d}", .{i});
        copy.opened(t.allocator, path, now);
        copy.teach(t.allocator, path, path);
    }
    try t.expectEqual(max_recent, copy.recent.count());
    try t.expectEqual(max_picks, copy.picks.items.len);
    copy.parse(t.allocator, "{\"recent\":[{\"path\":\"/future\",\"warm\":9223372036854775807}]," ++
        "\"picks\":[{\"query\":\"bad\\tkey\",\"path\":\"/bad\"}]}", now);
    try t.expect(copy.boost("/future", 0, now) <= 250);
    try t.expect(copy.chosen("bad") == null);
    var path: [path_max]u8 = @splat('"');
    for (0..max_recent) |i| {
        _ = try std.fmt.bufPrint(&path, "/{d}", .{i});
        copy.opened(t.allocator, &path, now + @as(i64, @intCast(i)) + 1);
    }
    const large = copy.encode(t.allocator).?;
    defer t.allocator.free(large);
    try t.expect(large.len > 256 * 1024);
    var again: Learning = .{};
    defer again.deinit(t.allocator);
    again.parse(t.allocator, large, now);
    try t.expectEqual(copy.recent.count(), again.recent.count());
}
