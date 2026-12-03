//! Conversions typed into the bar: "10 km to mi", "32 f in c", "1.5 GiB to
//! MB", "100 usd to ttd", "$20 in eur", with math around them: "35 * 7 ttd
//! to usd" converts 245 TTD, "10 km to mi / 2" halves the miles. All of it
//! is pure parsing; calc.zig works out the math. Money is converted by
//! whatever rates `answer` is handed (a `Lookup`; rates_table.zig's table).
const std = @import("std");
const assert = std.debug.assert;
const calc = @import("calc.zig");

const Family = enum {
    length,
    mass,
    temperature,
    volume,
    area,
    speed,
    data,
    time,
    pressure,
    energy,
};

/// `names` are comma-separated, matched in any case; the first is shown. A value in
/// the family's base unit is `v * scale + offset`.
const Unit = struct { family: Family, names: []const u8, scale: f64, offset: f64 = 0 };

const units = [_]Unit{
    .{ .family = .length, .names = "m,meter,meters,metre,metres", .scale = 1 },
    .{ .family = .length, .names = "km,kilometer,kilometers,kilometre,kilometres", .scale = 1000 },
    .{
        .family = .length,
        .names = "cm,centimeter,centimeters,centimetre,centimetres",
        .scale = 0.01,
    },
    .{
        .family = .length,
        .names = "mm,millimeter,millimeters,millimetre,millimetres",
        .scale = 0.001,
    },
    .{ .family = .length, .names = "um,µm,micron,microns,micrometer,micrometers", .scale = 1e-6 },
    .{ .family = .length, .names = "nm,nanometer,nanometers", .scale = 1e-9 },
    .{ .family = .length, .names = "mi,mile,miles", .scale = 1609.344 },
    .{ .family = .length, .names = "yd,yds,yard,yards", .scale = 0.9144 },
    .{ .family = .length, .names = "ft,foot,feet", .scale = 0.3048 },
    .{ .family = .length, .names = "in,inch,inches", .scale = 0.0254 },
    .{ .family = .mass, .names = "kg,kilogram,kilograms,kilo,kilos", .scale = 1 },
    .{ .family = .mass, .names = "g,gram,grams", .scale = 0.001 },
    .{ .family = .mass, .names = "mg,milligram,milligrams", .scale = 1e-6 },
    .{ .family = .mass, .names = "lb,lbs,pound,pounds", .scale = 0.45359237 },
    .{ .family = .mass, .names = "oz,ounce,ounces", .scale = 0.028349523125 },
    .{ .family = .mass, .names = "st,stone,stones", .scale = 6.35029318 },
    .{ .family = .mass, .names = "t,tonne,tonnes", .scale = 1000 },
    .{ .family = .mass, .names = "ton,tons", .scale = 907.18474 },
    .{ .family = .temperature, .names = "°C,c,celsius", .scale = 1 },
    .{
        .family = .temperature,
        .names = "°F,f,fahrenheit",
        .scale = 5.0 / 9.0,
        .offset = -160.0 / 9.0,
    },
    .{ .family = .temperature, .names = "K,kelvin", .scale = 1, .offset = -273.15 },
    .{ .family = .volume, .names = "L,liter,liters,litre,litres", .scale = 1 },
    .{
        .family = .volume,
        .names = "mL,milliliter,milliliters,millilitre,millilitres",
        .scale = 0.001,
    },
    .{ .family = .volume, .names = "gal,gallon,gallons", .scale = 3.785411784 },
    .{ .family = .volume, .names = "qt,quart,quarts", .scale = 0.946352946 },
    .{ .family = .volume, .names = "pt,pint,pints", .scale = 0.473176473 },
    .{ .family = .volume, .names = "cup,cups", .scale = 0.2365882365 },
    .{
        .family = .volume,
        .names = "floz,fl oz,fluid ounce,fluid ounces",
        .scale = 0.0295735295625,
    },
    .{ .family = .volume, .names = "tbsp,tablespoon,tablespoons", .scale = 0.01478676478125 },
    .{ .family = .volume, .names = "tsp,teaspoon,teaspoons", .scale = 0.00492892159375 },
    .{
        .family = .area,
        .names = "m2,m²,sqm,square meter,square meters,square metre,square metres",
        .scale = 1,
    },
    .{ .family = .area, .names = "km2,km²,sqkm,square kilometer,square kilometers", .scale = 1e6 },
    .{ .family = .area, .names = "cm2,cm²,sqcm", .scale = 1e-4 },
    .{ .family = .area, .names = "ha,hectare,hectares", .scale = 1e4 },
    .{ .family = .area, .names = "acre,acres", .scale = 4046.8564224 },
    .{ .family = .area, .names = "ft2,ft²,sqft,square foot,square feet", .scale = 0.09290304 },
    .{ .family = .area, .names = "yd2,yd²,sqyd", .scale = 0.83612736 },
    .{ .family = .area, .names = "mi2,mi²,sqmi,square mile,square miles", .scale = 2589988.110336 },
    .{ .family = .speed, .names = "m/s,mps", .scale = 1 },
    .{ .family = .speed, .names = "km/h,kmh,kph,kmph", .scale = 1.0 / 3.6 },
    .{ .family = .speed, .names = "mph,mi/h", .scale = 0.44704 },
    .{ .family = .speed, .names = "kn,kt,knot,knots", .scale = 1852.0 / 3600.0 },
    .{ .family = .speed, .names = "ft/s,fps", .scale = 0.3048 },
    .{ .family = .data, .names = "B,byte,bytes", .scale = 1 },
    .{ .family = .data, .names = "KB,kilobyte,kilobytes", .scale = 1e3 },
    .{ .family = .data, .names = "MB,megabyte,megabytes", .scale = 1e6 },
    .{ .family = .data, .names = "GB,gigabyte,gigabytes", .scale = 1e9 },
    .{ .family = .data, .names = "TB,terabyte,terabytes", .scale = 1e12 },
    .{ .family = .data, .names = "KiB,kibibyte,kibibytes", .scale = 1 << 10 },
    .{ .family = .data, .names = "MiB,mebibyte,mebibytes", .scale = 1 << 20 },
    .{ .family = .data, .names = "GiB,gibibyte,gibibytes", .scale = 1 << 30 },
    .{ .family = .data, .names = "TiB,tebibyte,tebibytes", .scale = 1 << 40 },
    .{ .family = .time, .names = "s,sec,secs,second,seconds", .scale = 1 },
    .{ .family = .time, .names = "ms,msec,millisecond,milliseconds", .scale = 0.001 },
    .{ .family = .time, .names = "min,mins,minute,minutes", .scale = 60 },
    .{ .family = .time, .names = "h,hr,hrs,hour,hours", .scale = 3600 },
    .{ .family = .time, .names = "d,day,days", .scale = 86400 },
    .{ .family = .time, .names = "wk,week,weeks", .scale = 7 * 86400 },
    .{ .family = .time, .names = "mo,month,months", .scale = 2629746 },
    .{ .family = .time, .names = "y,yr,yrs,year,years", .scale = 31556952 },
    .{ .family = .pressure, .names = "Pa,pascal,pascals", .scale = 1 },
    .{ .family = .pressure, .names = "hPa,mbar,hectopascal,hectopascals,millibar", .scale = 100 },
    .{ .family = .pressure, .names = "kPa,kilopascal,kilopascals", .scale = 1000 },
    .{ .family = .pressure, .names = "bar,bars", .scale = 100_000 },
    .{ .family = .pressure, .names = "atm,atmosphere,atmospheres", .scale = 101_325 },
    .{ .family = .pressure, .names = "psi", .scale = 0.45359237 * 9.80665 / 0.00064516 },
    .{ .family = .pressure, .names = "mmHg", .scale = 133.322387415 },
    .{ .family = .energy, .names = "J,joule,joules", .scale = 1 },
    .{ .family = .energy, .names = "kJ,kilojoule,kilojoules", .scale = 1000 },
    .{ .family = .energy, .names = "cal,calorie,calories", .scale = 4.184 },
    .{ .family = .energy, .names = "kcal,kilocalorie,kilocalories", .scale = 4184 },
    .{ .family = .energy, .names = "Wh,watt-hour,watt-hours,watt hour,watt hours", .scale = 3600 },
    .{
        .family = .energy,
        .names = "kWh,kilowatt-hour,kilowatt-hours,kilowatt hour,kilowatt hours",
        .scale = 3_600_000,
    },
    .{
        .family = .energy,
        .names = "BTU,british thermal unit,british thermal units",
        .scale = 1055.05585262,
    },
};

/// The longest unit name an answer gives (`first`), for the room it is shown in.
pub const unit_name_len = blk: {
    @setEvalBranchQuota(10_000);
    var n: usize = 0;
    for (&units) |*u| n = @max(n, first(u).len);
    break :blk n;
};

fn unit(name: []const u8) ?*const Unit {
    if (name.len == 0) return null;
    for (&units) |*u| {
        var it = std.mem.splitScalar(u8, u.names, ',');
        while (it.next()) |n| if (std.ascii.eqlIgnoreCase(n, name)) return u;
    }
    return null;
}

const symbols = [_]struct { sym: []const u8, code: []const u8 }{
    .{ .sym = "$", .code = "usd" },
    .{ .sym = "€", .code = "eur" },
    .{ .sym = "£", .code = "gbp" },
    .{ .sym = "¥", .code = "jpy" },
};

/// The lowercase currency code `word` is: three letters, or a symbol.
fn code(word: []const u8, buf: *[3]u8) ?[]const u8 {
    for (symbols) |s| if (std.mem.eql(u8, word, s.sym)) return s.code;
    if (word.len != 3) return null;
    for (word, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c)) return null;
        buf[i] = std.ascii.toLower(c);
    }
    return buf;
}

const Parsed = struct {
    amount: f64,
    from: []const u8,
    to: []const u8,
    /// Operators the converted value goes through ("* 12"), or empty.
    ops: []const u8 = "",
};

/// "<amount> <from> to|in <to>", or "<symbol><amount> to|in <to>", either
/// followed by operators on the converted value: "12 ttd to usd * 12". The
/// amount is any math (`calc.lead`): "3 * 10 km", "(2 + 3) km", "1,500 m".
/// Whether the names mean anything, and the operators, is for `answer`.
fn parse(query: []const u8) ?Parsed {
    const p = split(query) orelse return null;
    return if (p.to.len == 0) null else p;
}

fn split(query: []const u8) ?Parsed {
    var s = std.mem.trim(u8, query, " \t");
    var from: []const u8 = "";
    for (symbols) |sym| if (std.mem.startsWith(u8, s, sym.sym)) {
        from = sym.sym;
        s = std.mem.trimStart(u8, s[sym.sym.len..], " ");
        break;
    };
    const head = calc.lead(s) orelse return null;
    const rest = std.mem.trim(u8, head.rest, " \t");
    const destination = if (from.len > 0) blk: {
        if (!separatorAt(rest, 0)) return null;
        break :blk rest[2..];
    } else blk: {
        // The last separator leaves inches in a mixed amount ("5 ft 3 in to cm").
        var separator: ?usize = null;
        var at: usize = 1;
        while (at + 3 <= rest.len) : (at += 1) {
            if (rest[at] != ' ' and rest[at] != '\t') continue;
            if (at + 3 == rest.len and separator != null) continue;
            if (separatorAt(rest, at + 1)) separator = at;
        }
        const end = separator orelse return null;
        from = std.mem.trim(u8, rest[0..end], " \t");
        break :blk rest[end + 3 ..];
    };
    const tail = std.mem.trim(u8, destination, " \t");
    const cut = opsStart(tail);
    const to = std.mem.trimEnd(u8, tail[0..cut], " \t");
    return .{ .amount = head.value, .from = from, .to = to, .ops = tail[cut..] };
}

fn separatorAt(s: []const u8, at: usize) bool {
    if (s.len - at < 2) return false;
    if (s.len > at + 2 and s[at + 2] != ' ' and s[at + 2] != '\t') return false;
    const word = s[at..][0..2];
    return std.ascii.eqlIgnoreCase(word, "to") or std.ascii.eqlIgnoreCase(word, "in");
}

pub const Pair = struct { from: []const u8, to: []const u8 };

/// Canonical names in `buf` for currencies, static names for units.
pub fn pairNames(from: []const u8, to: []const u8, buf: *[6]u8) ?Pair {
    const a = unit(from);
    const b = unit(to);
    if (a != null or b != null) {
        const x = a orelse return null;
        const y = b orelse return null;
        if (x.family != y.family or x == y) return null;
        return .{ .from = first(x), .to = first(y) };
    }
    const f = code(from, buf[0..3]) orelse return null;
    const t = code(to, buf[3..6]) orelse return null;
    if (std.mem.eql(u8, f, t)) return null;
    return .{ .from = f, .to = t };
}

pub fn pair(query: []const u8, buf: *[6]u8) ?Pair {
    const p = parse(query) orelse return null;
    const source = sourceAmount(p.amount, p.from);
    return pairNames(if (source) |a| first(a.unit) else p.from, p.to, buf);
}

pub const Target = struct { from: []const u8, prefix: []const u8 };

/// A conversion's target being typed; operators after it end completion.
pub fn target(query: []const u8, buf: *[3]u8) ?Target {
    const p = split(query) orelse return null;
    if (p.ops.len > 0) return null;
    const from = if (sourceAmount(p.amount, p.from)) |a|
        first(a.unit)
    else
        code(p.from, buf) orelse return null;
    return .{ .from = from, .prefix = p.to };
}

const common = [_]Pair{
    .{ .from = "cm", .to = "in" },    .{ .from = "in", .to = "cm" },
    .{ .from = "mm", .to = "in" },    .{ .from = "m", .to = "ft" },
    .{ .from = "ft", .to = "m" },     .{ .from = "yd", .to = "m" },
    .{ .from = "km", .to = "mi" },    .{ .from = "mi", .to = "km" },
    .{ .from = "oz", .to = "lb" },    .{ .from = "lb", .to = "kg" },
    .{ .from = "kg", .to = "lb" },    .{ .from = "g", .to = "oz" },
    .{ .from = "°C", .to = "°F" },
    .{ .from = "°F", .to = "°C" },
    .{ .from = "K", .to = "°C" },
    .{ .from = "L", .to = "gal" },    .{ .from = "gal", .to = "L" },
    .{ .from = "mL", .to = "floz" },  .{ .from = "floz", .to = "mL" },
    .{ .from = "cup", .to = "mL" },   .{ .from = "m2", .to = "ft2" },
    .{ .from = "ft2", .to = "m2" },   .{ .from = "km/h", .to = "mph" },
    .{ .from = "mph", .to = "km/h" }, .{ .from = "h", .to = "min" },
    .{ .from = "min", .to = "s" },    .{ .from = "s", .to = "min" },
    .{ .from = "psi", .to = "bar" },  .{ .from = "bar", .to = "psi" },
    .{ .from = "kJ", .to = "kcal" },  .{ .from = "kcal", .to = "kJ" },
    .{ .from = "GB", .to = "MB" },    .{ .from = "MB", .to = "GB" },
    .{ .from = "GiB", .to = "GB" },   .{ .from = "usd", .to = "eur" },
    .{ .from = "eur", .to = "usd" },  .{ .from = "gbp", .to = "usd" },
    .{ .from = "ttd", .to = "usd" },
};

/// Only the suffix is returned; accepting it remains the field's own action.
pub fn completion(query: []const u8, choices: []const Pair, buf: []u8) []const u8 {
    var currency: [3]u8 = undefined;
    const t = target(query, &currency) orelse return "";
    if (unit(t.from)) |from| {
        if (unit(t.prefix)) |to| if (from.family == to.family) return "";
    } else if (t.prefix.len == 3) return "";
    for (choices) |p| if (std.ascii.eqlIgnoreCase(p.from, t.from)) {
        if (suffix(query, t, p.to, buf)) |more| return more;
    };
    for (common) |p| if (std.ascii.eqlIgnoreCase(p.from, t.from)) {
        if (suffix(query, t, p.to, buf)) |more| return more;
    };
    if (unit(t.from)) |from| {
        for (&units) |*u| {
            if (u.family != from.family or u == from) continue;
            if (suffix(query, t, first(u), buf)) |more| return more;
        }
    } else {
        for ([_][]const u8{ "usd", "eur", "gbp", "jpy", "cad" }) |to| {
            if (suffix(query, t, to, buf)) |more| return more;
        }
    }
    return "";
}

fn suffix(query: []const u8, t: Target, to: []const u8, buf: []u8) ?[]const u8 {
    var names: [6]u8 = undefined;
    _ = pairNames(t.from, to, &names) orelse return null;
    if (!std.ascii.startsWithIgnoreCase(to, t.prefix) or to.len <= t.prefix.len) return null;
    const space = t.prefix.len == 0 and query.len > 0 and
        query[query.len - 1] != ' ' and query[query.len - 1] != '\t';
    return std.fmt.bufPrint(buf, "{s}{s}", .{
        if (space) " " else "", to[t.prefix.len..],
    }) catch null;
}

/// Where the operators after a conversion's target begin ("usd * 12" at the
/// `*`), or `s.len`. A slash between letters is a unit's own ("km/h").
fn opsStart(s: []const u8) usize {
    if (unitPrefix(s)) |known| {
        var end = known.len;
        while (end < s.len and (s[end] == ' ' or s[end] == '\t')) end += 1;
        return end;
    }
    for (s, 0..) |ch, i| {
        const in_unit = ch == '/' and i > 0 and i + 1 < s.len and
            std.ascii.isAlphabetic(s[i - 1]) and std.ascii.isAlphabetic(s[i + 1]);
        if (calc.opLen(s[i..]) > 0 and !in_unit) return i;
    }
    return s.len;
}

/// Currency rates to convert money with: `perUsd` is a lowercase code's
/// worth of one USD (null when unknown), `date` the day they are for
/// (YYYY-MM-DD).
pub const Lookup = struct {
    ctx: *const anyopaque,
    perUsd: *const fn (ctx: *const anyopaque, code: []const u8) ?f64,
    date: [10]u8,
};

pub const UnitAnswer = struct { amount: f64, value: f64, from: []const u8, to: []const u8 };
pub const Money = struct {
    amount: f64,
    value: f64,
    /// One unit of `from` in `to`.
    rate: f64,
    from: [3]u8,
    to: [3]u8,
    date: [10]u8,
};

pub const Answer = union(enum) {
    unit: UnitAnswer,
    money: Money,
    /// Currencies by the look of it, but there is no table to say.
    pending,
};

/// What `query` converts to, or null if it is not a conversion: unknown
/// names, units of different kinds ("10 m to min"), or math that doesn't
/// compute around it ("10 km to mi *"). The answer's `amount` is the math
/// before the units worked out, its `value` the converted one carried
/// through the operators after them.
pub fn answer(query: []const u8, rates: ?Lookup) ?Answer {
    const p = parse(query) orelse return null;
    const source = sourceAmount(p.amount, p.from);
    const b = unit(p.to);
    if (source != null or b != null) {
        const a = source orelse return null;
        const x = a.unit;
        const y = b orelse return null;
        if (x.family != y.family) return null;
        const v = calc.carry(((a.amount * x.scale + x.offset) - y.offset) / y.scale, p.ops) orelse
            return null;
        return .{ .unit = .{ .amount = a.amount, .value = v, .from = first(x), .to = first(y) } };
    }
    var fb: [3]u8 = undefined;
    var tb: [3]u8 = undefined;
    const f = code(p.from, &fb) orelse return null;
    const t = code(p.to, &tb) orelse return null;
    const table = rates orelse {
        // Nothing to convert with yet: the operators are tried on the
        // amount, which has the answer's sign, so bad math is not pending.
        _ = calc.carry(p.amount, p.ops) orelse return null;
        return .pending;
    };
    const rf = table.perUsd(table.ctx, f) orelse return null;
    const rt = table.perUsd(table.ctx, t) orelse return null;
    const rate = rt / rf;
    const v = calc.carry(p.amount * rate, p.ops) orelse return null;
    var m: Money = .{
        .amount = p.amount,
        .value = v,
        .rate = rate,
        .from = undefined,
        .to = undefined,
        .date = table.date,
    };
    _ = std.ascii.upperString(&m.from, f);
    _ = std.ascii.upperString(&m.to, t);
    return .{ .money = m };
}

const Amount = struct { amount: f64, unit: *const Unit };

fn sourceAmount(value: f64, text: []const u8) ?Amount {
    if (unit(text)) |u| return .{ .amount = value, .unit = u };
    const head = unitPrefix(text) orelse return null;
    if (head.u.family == .temperature) return null;
    var total = value;
    var rest = std.mem.trim(u8, text[head.len..], " \t");
    var parts: usize = 1;
    while (rest.len > 0) {
        if (parts == 8) return null;
        const number = calc.lead(rest) orelse return null;
        if (number.value < 0) return null;
        const tail = std.mem.trimStart(u8, number.rest, " \t");
        const next = unitPrefix(tail) orelse return null;
        if (next.u.family != head.u.family) return null;
        const signed = if (value < 0) -number.value else number.value;
        total += signed * next.u.scale / head.u.scale;
        rest = std.mem.trim(u8, tail[next.len..], " \t");
        parts += 1;
    }
    if (!std.math.isFinite(total)) return null;
    return .{ .amount = total, .unit = head.u };
}

const UnitPrefix = struct { u: *const Unit, len: usize };

fn unitPrefix(text: []const u8) ?UnitPrefix {
    var best: ?UnitPrefix = null;
    for (&units) |*u| {
        var names = std.mem.splitScalar(u8, u.names, ',');
        while (names.next()) |name| {
            if (!std.ascii.startsWithIgnoreCase(text, name)) continue;
            if (text.len > name.len and std.ascii.isAlphabetic(text[name.len])) continue;
            if (best == null or name.len > best.?.len) best = .{ .u = u, .len = name.len };
        }
    }
    return best;
}

fn first(u: *const Unit) []const u8 {
    return u.names[0 .. std.mem.indexOfScalar(u8, u.names, ',') orelse u.names.len];
}

/// `v` to `decimals` places, with thousands separators when `grouped`;
/// `calc.scientific` when the grouped form doesn't fit `buf`.
fn fixed(buf: []u8, v: f64, decimals: usize, grouped: bool) []const u8 {
    assert(buf.len >= calc.scientific_len);
    var tmp: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{d:.[1]}", .{ v, decimals }) catch
        return calc.scientific(buf, v);
    const g = calc.group(buf, s) orelse return calc.scientific(buf, v);
    if (grouped) return g;
    @memcpy(buf[0..s.len], s);
    return buf[0..s.len];
}

/// A converted amount of money: two places, more for a tiny one.
pub fn formatMoney(buf: []u8, v: f64, grouped: bool) []const u8 {
    const a = @abs(v);
    const places: usize = if (a >= 0.01 or
        a == 0) 2 else @intFromFloat(@min(10, @ceil(-@log10(a)) + 2));
    return fixed(buf, v, places, grouped);
}

/// The room `formatRate` takes.
const rate_len = 32;

/// An exchange rate to six significant digits, without trailing zeros.
pub fn formatRate(buf: []u8, v: f64) []const u8 {
    const places: usize = @intFromFloat(std.math.clamp(5 - @floor(@log10(@abs(v))), 0, 12));
    const s = fixed(buf, v, places, false);
    if (std.mem.indexOfScalar(u8, s, '.') == null or std.mem.indexOfScalar(u8, s, 'e') != null)
        return s;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
}

/// The room `rateLine` takes.
pub const rate_line_len = "1 USD =  TTD · 2026-11-03".len + rate_len;

/// "1 USD = 6.785 TTD · 2026-11-03".
pub fn rateLine(buf: []u8, m: Money) []const u8 {
    assert(buf.len >= rate_line_len);
    var rb: [rate_len]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "1 {s} = {s} {s} · {s}",
        .{ m.from, formatRate(&rb, m.rate), m.to, m.date },
    ) catch unreachable;
}

/// A number as an answer writes it beside a unit or a currency code. The
/// row and what it copies take the same room, so they agree on the form.
pub const number_len = 32;

/// The room `formatUnit` takes.
pub const unit_len = number_len + " ".len + unit_name_len;

/// The unit answer as the row shows it, and as Return copies it.
pub fn formatUnit(buf: []u8, a: UnitAnswer, grouped: bool) []const u8 {
    assert(buf.len >= unit_len);
    var nb: [number_len]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "{s} {s}",
        .{ formatUnitValue(&nb, a.value, grouped), a.to },
    ) catch unreachable;
}

pub fn formatUnitValue(buf: []u8, v: f64, grouped: bool) []const u8 {
    if (v != 0 and @abs(v) < 1e-4) return calc.scientific(buf, v);
    return calc.format(buf, v, grouped);
}

const testing = std.testing;

fn unitValue(q: []const u8) ?f64 {
    return switch (answer(q, null) orelse return null) {
        .unit => |u| u.value,
        else => null,
    };
}

fn expectUnit(want: f64, q: []const u8) !void {
    const got = unitValue(q) orelse return error.NotAConversion;
    try testing.expectApproxEqRel(want, got, 1e-9);
}

test "each unit family converts" {
    try expectUnit(6.21371192237334, "10 km to mi");
    try expectUnit(304.8, "1000 ft to m");
    try expectUnit(25.4, "1 in to mm");
    try expectUnit(1000, "1 kg to g");
    try expectUnit(16, "1 lb to oz");
    try expectUnit(3.785411784, "1 gal to l");
    try expectUnit(2, "2000 ml to l");
    try expectUnit(10000, "1 ha to m2");
    try expectUnit(43560, "1 acre to sqft");
    try expectUnit(36, "10 m/s to km/h");
    try expectUnit(26.8224, "60 mph to m/s");
    try expectUnit(120, "2 h to min");
    try expectUnit(86400, "1 day to s");
}

test "forms and spellings" {
    try expectUnit(6.21371192237334, "10km in miles");
    try expectUnit(6.21371192237334, "10 KM TO MI");
    try expectUnit(6.21371192237334, "10 Kilometers To Miles");
    try expectUnit(2.54, "1 inch in cm");
    try expectUnit(2.54, "1 in in cm");
    try expectUnit(2.54, "1 in to cm");
    try expectUnit(1.5, "1,500 m to km");
    try expectUnit(-1000, "-1 km to m");
    try expectUnit(0.5, ".5 km to km");
    try expectUnit(29.5735295625, "1 fl oz to ml");
    try expectUnit(29.5735295625, "1 floz to ml");
    // Forms from before math came around them.
    try expectUnit(1500, "1,500,000 m to km");
    try expectUnit(1609.344, "1mi in m");
    try expectUnit(6.21371192237334, "  10 km to mi  ");
}

test "temperature has offsets" {
    try expectUnit(0, "32 f to c");
    try expectUnit(100, "212 °F to °C");
    try expectUnit(273.15, "0 c to k");
    try expectUnit(-459.67, "0 k to f");
    try expectUnit(-40, "-40 c to f");
    try expectUnit(37, "98.6 f to c");
}

test "data units are decimal or binary by name" {
    try expectUnit(1000, "1 kb to b");
    try expectUnit(1024, "1 kib to b");
    try expectUnit(1610.612736, "1.5 GiB in MB");
    try expectUnit(1024, "1 GiB to MiB");
    try expectUnit(1000, "1 TB to GB");
    try expectUnit(1e12 / 1099511627776.0, "1 tb to tib");
}

test "unclear or mismatched names are not conversions" {
    try testing.expect(answer("10 m to min", null) == null);
    try testing.expect(answer("10 min to m", null) == null);
    try testing.expect(answer("10 kg to km", null) == null);
    try testing.expect(answer("10 c to kg", null) == null);
    try testing.expect(answer("10 km to usd", null) == null);
    try testing.expect(answer("10 usd to km", null) == null);
    try testing.expect(answer("10 foobar to bar", null) == null);
    try testing.expect(answer("10 km to", null) == null);
    try testing.expect(answer("10 km mi", null) == null);
    try testing.expect(answer("km to mi", null) == null);
    try testing.expect(answer("to mi", null) == null);
    try testing.expect(answer("10 to mi", null) == null);
    try testing.expect(answer("10 km to mi to ft", null) == null);
    try testing.expect(answer("safari", null) == null);
    try testing.expect(answer("2 + 2", null) == null);
    try testing.expect(answer("1 e to c", null) == null);
}

test "the parser splits on the first separator" {
    const p = parse("  1.5 GiB in MB ").?;
    try testing.expectEqual(@as(f64, 1.5), p.amount);
    try testing.expectEqualStrings("GiB", p.from);
    try testing.expectEqualStrings("MB", p.to);
    const q = parse("$20 to eur").?;
    try testing.expectEqual(@as(f64, 20), q.amount);
    try testing.expectEqualStrings("$", q.from);
    try testing.expectEqualStrings("eur", q.to);
    const w = parse("10 fl oz to ml").?;
    try testing.expectEqualStrings("fl oz", w.from);
    try testing.expect(parse("$ to eur") == null);
    try testing.expect(parse("$20 eur") == null);
    // The math before the units is the amount; operators after the target
    // are kept apart, and old forms have none.
    try testing.expectEqualStrings("", parse("10km in miles").?.ops);
    const e = parse("35 * 7 ttd to usd").?;
    try testing.expectEqual(@as(f64, 245), e.amount);
    try testing.expectEqualStrings("ttd", e.from);
    try testing.expectEqualStrings("usd", e.to);
    try testing.expectEqualStrings("", e.ops);
    const o = parse("12 ttd to usd * 12").?;
    try testing.expectEqual(@as(f64, 12), o.amount);
    try testing.expectEqualStrings("usd", o.to);
    try testing.expectEqualStrings("* 12", o.ops);
    const v = parse("10 m/s to km/h / 2").?;
    try testing.expectEqualStrings("m/s", v.from);
    try testing.expectEqualStrings("km/h", v.to);
    try testing.expectEqualStrings("/ 2", v.ops);
    try testing.expectEqualStrings("/2", parse("10 km to mi/2").?.ops);
    const f = parse("1 cup to fl oz × 2").?;
    try testing.expectEqualStrings("fl oz", f.to);
    try testing.expectEqualStrings("× 2", f.ops);
    const d = parse("$20 * 3 in eur").?;
    try testing.expectEqual(@as(f64, 60), d.amount);
    try testing.expectEqualStrings("$", d.from);
    try testing.expectEqualStrings("eur", d.to);
    try testing.expect(parse("10 km to * 2") == null);
}

test "partial conversion targets preserve dimensions, separators and typed prefixes" {
    var buf: [unit_name_len + 1]u8 = undefined;
    const choices = [_]Pair{
        .{ .from = "cm", .to = "in" },
        .{ .from = "bbd", .to = "ttd" },
        .{ .from = "oz", .to = "kg" },
    };
    for ([_]struct { []const u8, []const u8 }{
        .{ "12cm to", " in" },
        .{ "12cm to ", "in" },
        .{ "12 CM IN i", "n" },
        .{ "12 oz to k", "g" },
        .{ "12 BBD to t", "td" },
        .{ "(2 + 3) bbd to ", "ttd" },
        .{ "5 ft 3 in to c", "m" },
    }) |case| try testing.expectEqualStrings(case[1], completion(case[0], &choices, &buf));
    for ([_][]const u8{
        "12cm to in",   "12 oz to kg",    "12 oz to kg *", "12 oz to / 2",
        "12 foobar to", "12 cm tomorrow", "safari",        "bbd to",
        "12 to",
    }) |query| try testing.expectEqualStrings("", completion(query, &choices, &buf));
    var names: [6]u8 = undefined;
    try testing.expect(pairNames("cm", "kg", &names) == null);
    try testing.expect(pairNames("ttd", "cm", &names) == null);
    const p = pair("5 ft 3 in to centimeters", &names).?;
    try testing.expectEqualStrings("ft", p.from);
    try testing.expectEqualStrings("cm", p.to);
    try expectUnit(12.0 / 2.54, "12cm to in");
}

const sample_table = [_]struct { []const u8, f64 }{
    .{ "usd", 1 },
    .{ "ttd", 6.785 },
    .{ "eur", 0.86 },
    .{ "gbp", 0.75 },
    .{ "jpy", 150.0 },
};

fn samplePerUsd(_: *const anyopaque, c: []const u8) ?f64 {
    for (sample_table) |e| if (std.mem.eql(u8, e[0], c)) return e[1];
    return null;
}

const sample: Lookup = .{ .ctx = &sample_table, .perUsd = samplePerUsd, .date = "2026-11-03".* };

test "currencies cross through the dollar" {
    const m = answer("100 USD in TTD", sample).?.money;
    try testing.expectApproxEqRel(@as(f64, 678.5), m.value, 1e-12);
    try testing.expectEqualStrings("USD", &m.from);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("678.50", formatMoney(&buf, m.value, false));
    try testing.expectEqualStrings("1 USD = 6.785 TTD · 2026-11-03", rateLine(&buf, m));
    const x = answer("100 eur to gbp", sample).?.money;
    try testing.expectApproxEqRel(@as(f64, 100 * 0.75 / 0.86), x.value, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 0.75 / 0.86), x.rate, 1e-12);
    try testing.expectEqualStrings("1 EUR = 0.872093 GBP · 2026-11-03", rateLine(&buf, x));
    try testing.expectApproxEqRel(@as(f64, 86), answer("$100 to €", sample).?.money.value, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 86), answer("100 $ to €", sample).?.money.value, 1e-12);
    try testing.expectApproxEqRel(
        @as(f64, 15000),
        answer("100 $ in ¥", sample).?.money.value,
        1e-12,
    );
    try testing.expectApproxEqRel(
        @as(f64, 100.0 / 0.75),
        answer("£100 in usd", sample).?.money.value,
        1e-12,
    );
    try testing.expect(answer("100 usd to xyz", sample) == null);
    try testing.expect(answer("10 foo to bar", sample) == null);
    try testing.expect(answer("100 usd to ttd", null).? == .pending);
    try testing.expect(answer("100 usd to km", null) == null);
}

test "math around a conversion: the amount before it, the answer after it" {
    const a = answer("35 * 7 ttd to usd", sample).?.money;
    try testing.expectEqual(@as(f64, 245), a.amount);
    try testing.expectApproxEqRel(@as(f64, 245.0 / 6.785), a.value, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 1.0 / 6.785), a.rate, 1e-12);
    try testing.expectEqualStrings("TTD", &a.from);
    try testing.expectEqualStrings("USD", &a.to);
    // The rate is still one of `from`: the operators act on the answer.
    const b = answer("12 ttd to usd * 12", sample).?.money;
    try testing.expectEqual(@as(f64, 12), b.amount);
    try testing.expectApproxEqRel(@as(f64, 12.0 * 12 / 6.785), b.value, 1e-12);
    try testing.expectApproxEqRel(@as(f64, 1.0 / 6.785), b.rate, 1e-12);
    const c = answer("3 * 10 km to mi", null).?.unit;
    try testing.expectEqual(@as(f64, 30), c.amount);
    try testing.expectApproxEqRel(@as(f64, 30000.0 / 1609.344), c.value, 1e-12);
    try testing.expectEqualStrings("km", c.from);
    try testing.expectEqualStrings("mi", c.to);
    const d = answer("10 km to mi / 2", null).?.unit;
    try testing.expectEqual(@as(f64, 10), d.amount);
    try testing.expectApproxEqRel(@as(f64, 10000.0 / 1609.344 / 2.0), d.value, 1e-12);
    const e = answer("$20 * 3 in eur", sample).?.money;
    try testing.expectEqual(@as(f64, 60), e.amount);
    try testing.expectApproxEqRel(@as(f64, 51.6), e.value, 1e-12);
    try testing.expectEqualStrings("USD", &e.from);
    try testing.expectEqualStrings("EUR", &e.to);
    try expectUnit(10000, "(2 + 3) * 2 km to m");
    try expectUnit(2, "(1,500 + 500) m to km");
    try expectUnit(4000, "sqrt(16) km to m");
    try expectUnit(-6.21371192237334, "-(5 + 5) km to mi");
    try expectUnit(36, "2 * 5 m/s to km/h");
    try expectUnit(2 * 6.21371192237334 + 1, "10 km to mi * 2 + 1");
    try expectUnit(6.21371192237334 + 2, "10 km to mi + 1 * 2");
    try expectUnit(6.21371192237334 / 2.0, "10 km to mi / (1 + 1)");
    try expectUnit(6.21371192237334 / 2.0, "10 km to mi/2");
    try expectUnit(18, "10 m/s to km/h / 2");
    try expectUnit(180, "100 c to f - 32");
    try expectUnit(29.5735295625 * 2, "1 fl oz to ml × 2");
    try testing.expectApproxEqRel(
        @as(f64, 24.0 / 6.785),
        answer("12 ttd to usd * (1 + 1)", sample).?.money.value,
        1e-12,
    );
    try testing.expectApproxEqRel(
        @as(f64, 80),
        answer("$100 to € - 6", sample).?.money.value,
        1e-12,
    );
}

test "math that doesn't compute is not a conversion, pending or not" {
    for ([_][]const u8{
        "10 km to mi *",
        "10 km to mi / 0",
        "10 km to mi * 2 3",
        "10 km to mi * foo",
        "10 km to mi * (2",
        "10 km to mi )",
        "10 km to mi * 2 in cm",
        "10 km to * 2",
        "10 km * 2 to mi",
        "35 * km to mi",
        "* 7 km to mi",
        "(35 * 7 km to mi",
        "35 * 7) km to mi",
        "1/0 km to mi",
        "1e308 * 10 km to mi",
        "12 ttd to usd *",
        "12 ttd to usd / 0",
        "12 ttd * 2 to usd",
        "$20 * in eur",
        "$20 * 3 eur",
    }) |q| {
        try testing.expect(answer(q, null) == null);
        try testing.expect(answer(q, sample) == null);
    }
    try testing.expect(answer("35 * 7 ttd to usd", null).? == .pending);
    try testing.expect(answer("12 ttd to usd * 12", null).? == .pending);
    try testing.expect(answer("$20 * 3 in eur", null).? == .pending);
}

test "tiny unit results keep their digits" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "1e-12 km",
        formatUnit(&buf, answer("1 nm to km", null).?.unit, true),
    );
    try testing.expectEqualStrings(
        "9.09495e-13 TiB",
        formatUnit(&buf, answer("1 b to tib", null).?.unit, true),
    );
    try testing.expectEqualStrings(
        "1e-12",
        formatUnitValue(&buf, answer("1 nm to km", null).?.unit.value, false),
    );
    try testing.expectEqualStrings(
        "0.5 km",
        formatUnit(&buf, answer("500 m to km", null).?.unit, true),
    );
}

test "money and rates read as people write them" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1,234,567.50", formatMoney(&buf, 1234567.5, true));
    try testing.expectEqualStrings("-1,234.00", formatMoney(&buf, -1234, true));
    try testing.expectEqualStrings("999.00", formatMoney(&buf, 999, true));
    try testing.expectEqualStrings("0.00", formatMoney(&buf, 0, true));
    try testing.expectEqualStrings("0.000123", formatMoney(&buf, 0.000123456, true));
    try testing.expectEqualStrings("6.785", formatRate(&buf, 6.785));
    try testing.expectEqualStrings("1500", formatRate(&buf, 1500));
    try testing.expectEqualStrings("0.00001", formatRate(&buf, 0.00001));
    try testing.expectEqualStrings("1", formatRate(&buf, 1));
    const u = answer("1.5 GiB in MB", null).?.unit;
    try testing.expectEqualStrings("1610.612736 MB", formatUnit(&buf, u, true));
    const w = answer("2 km to mm", null).?.unit;
    try testing.expectEqualStrings("2,000,000 mm", formatUnit(&buf, w, true));
    try testing.expectEqualStrings("2000000 mm", formatUnit(&buf, w, false));
}

test "an amount too long to write out is scientific in the row and the copy" {
    var buf: [number_len]u8 = undefined;
    try testing.expectEqualStrings("1e25", formatMoney(&buf, 1e25, true));
    try testing.expectEqualStrings("1e25", formatMoney(&buf, 1e25, false));
    try testing.expectEqualStrings("1e40", formatRate(&buf, 1e40));
    var line: [unit_len]u8 = undefined;
    const u = answer("1e70 km to m", null).?.unit;
    try testing.expectEqualStrings("1e73 m", formatUnit(&line, u, true));
    try testing.expectEqualStrings("1e73", formatUnitValue(&buf, u.value, false));
}

test "mixed amounts, pressure and energy stay within their dimensions" {
    try expectUnit(160.02, "5 ft 3 in to cm");
    try expectUnit(-160.02, "-5 ft 3 in to cm");
    try expectUnit(90, "1 h 30 min to min");
    try expectUnit(29.5735295625, "1 fl oz to ml");
    try expectUnit(101.325, "1 atm to kPa");
    try expectUnit(1000, "1 bar to hpa");
    try expectUnit(3_600_000, "1 kWh to J");
    try expectUnit(4.184, "1 kcal to kJ");
    try expectUnit(1000, "1 kWh to watt-hours");
    try expectUnit(1, "1 Wh to watt hour");
    try expectUnit(30_000, "200 * 15% km to m");
    try expectUnit(55_000, "50 + 10% km to m");
    for ([_][]const u8{
        "5 ft 3 kg to cm", "5 ft 3 to cm", "10 c 2 c to f", "5 ft -3 in to cm",
    }) |q| try testing.expect(answer(q, null) == null);
}
