// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");

const UserAgentPool = @This();
const Allocator = std.mem.Allocator;

arena: std.heap.ArenaAllocator,
weights: []const u64,
candidates: []const std.ArrayList([:0]const u8),

const ConfigFile = struct {
    dataset: []const u8,
    profiles: []const ProfileConfig,
};

const ProfileConfig = struct {
    weight: std.json.Value,
    platforms: []const []const u8 = &.{},
    os: []const []const u8 = &.{},
    browsers: []const []const u8 = &.{},
    device_brands: []const []const u8 = &.{},
    min_version: ?std.json.Value = null,
};

const DatasetEntry = struct {
    useragent: []const u8,
    type: ?[]const u8 = null,
    os: ?[]const u8 = null,
    browser: ?[]const u8 = null,
    device_brand: ?[]const u8 = null,
    browser_version_major_minor: ?std.json.Value = null,

    fn matches(self: DatasetEntry, profile: ProfileConfig) bool {
        if (!matchesField(profile.platforms, self.type) or
            !matchesField(profile.os, self.os) or
            !matchesField(profile.browsers, self.browser) or
            !matchesField(profile.device_brands, self.device_brand))
        {
            return false;
        }
        if (profile.min_version) |min_version| {
            const version = numericVersion(self.browser_version_major_minor orelse return false) orelse return false;
            return version >= numericVersion(min_version).?;
        }
        return true;
    }
};

// Config diagnostics use one-based profile and line numbers.
pub const LoadLocation = union(enum) {
    config,
    dataset,
    profile: usize,
    line: usize,
};

pub fn load(allocator: Allocator, io: std.Io, config_path: []const u8, location: *LoadLocation) !UserAgentPool {
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const temporary = scratch.allocator();

    location.* = .config;
    const cwd = std.Io.Dir.cwd();
    const config_bytes = try cwd.readFileAlloc(io, config_path, temporary, .limited(1024 * 1024));
    const config = try std.json.parseFromSliceLeaky(ConfigFile, temporary, config_bytes, .{});
    if (config.dataset.len == 0 or std.mem.findScalar(u8, config.dataset, 0) != null) {
        return error.InvalidDatasetPath;
    }

    location.* = .dataset;
    const dataset_path = if (std.fs.path.isAbsolute(config.dataset))
        config.dataset
    else
        try std.fs.path.join(temporary, &.{ std.fs.path.dirname(config_path) orelse ".", config.dataset });
    const dataset = try cwd.readFileAlloc(io, dataset_path, temporary, .limited(16 * 1024 * 1024));
    return prepare(allocator, config.profiles, dataset, location);
}

fn prepare(allocator: Allocator, profiles: []const ProfileConfig, dataset: []const u8, location: *LoadLocation) !UserAgentPool {
    location.* = .config;
    if (profiles.len == 0) return error.EmptyProfiles;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const pooled = arena.allocator();
    const weights = try pooled.alloc(u64, profiles.len);
    const candidates = try pooled.alloc(std.ArrayList([:0]const u8), profiles.len);
    var total_weight: u64 = 0;
    for (profiles, weights, candidates, 1..) |profile, *weight, *list, index| {
        location.* = .{ .profile = index };
        const parsed_weight = if (profile.weight == .integer) std.math.cast(u32, profile.weight.integer) else null;
        weight.* = parsed_weight orelse return error.InvalidWeight;
        if (weight.* == 0) return error.InvalidWeight;
        total_weight = try std.math.add(u64, total_weight, weight.*);
        if (profile.min_version) |min_version| {
            if (numericVersion(min_version) == null) return error.InvalidMinVersion;
        }
        list.* = .empty;
    }

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    var line_number: usize = 0;
    var lines = std.mem.splitScalar(u8, dataset, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        line_number += 1;
        location.* = .{ .line = line_number };
        defer _ = scratch.reset(.retain_capacity);
        const entry = try std.json.parseFromSliceLeaky(DatasetEntry, scratch.allocator(), line, .{
            .ignore_unknown_fields = true,
        });
        if (entry.useragent.len == 0) return error.InvalidUserAgent;
        for (entry.useragent) |c| {
            if (!std.ascii.isPrint(c)) return error.InvalidUserAgent;
        }

        // A row shared by several profiles only needs one owned string.
        var owned: ?[:0]const u8 = null;
        for (profiles, candidates) |profile, *list| {
            if (entry.matches(profile)) {
                if (owned == null) owned = try pooled.dupeSentinel(u8, entry.useragent, 0);
                try list.append(pooled, owned.?);
            }
        }
    }

    for (candidates, 1..) |list, index| {
        if (list.items.len == 0) {
            location.* = .{ .profile = index };
            return error.NoMatchingUserAgents;
        }
    }

    return .{ .arena = arena, .weights = weights, .candidates = candidates };
}

pub fn deinit(self: *const UserAgentPool) void {
    self.arena.deinit();
}

pub fn pick(self: *const UserAgentPool, random: std.Random) [:0]const u8 {
    const index = random.weightedIndex(u64, self.weights);
    const candidates = self.candidates[index].items;
    return candidates[random.uintLessThan(usize, candidates.len)];
}

fn matchesField(choices: []const []const u8, value: ?[]const u8) bool {
    if (choices.len == 0) return true;
    const actual = value orelse return false;
    for (choices) |choice| {
        if (std.mem.eql(u8, choice, actual)) return true;
    }
    return false;
}

fn numericVersion(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| if (std.math.isFinite(n)) n else null,
        else => null,
    };
}

test "UserAgentPool: loads a relative dataset and samples weighted profiles" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "ua.json",
        .data =
        \\{"dataset":"browsers.jsonl","profiles":[
        \\  {"weight":1,"platforms":["desktop"],"os":["Windows"],"browsers":["Chrome"]},
        \\  {"weight":3,"platforms":["mobile"],"os":["Android"],"browsers":["Chrome Mobile"],"device_brands":["Generic_Android"],"min_version":125}
        \\]}
        ,
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "browsers.jsonl",
        .data =
        \\{"useragent":"Mozilla/5.0 Desktop","type":"desktop","os":"Windows","browser":"Chrome"}
        \\{"useragent":"Mozilla/5.0 Mobile","type":"mobile","os":"Android","browser":"Chrome Mobile","device_brand":"Generic_Android","browser_version_major_minor":125.0}
        \\{"useragent":"Old","type":"mobile","os":"Android","browser":"Chrome Mobile","device_brand":"Generic_Android","browser_version_major_minor":124.0}
        \\{"useragent":"WrongBrand","type":"mobile","os":"Android","browser":"Chrome Mobile","device_brand":"Samsung","browser_version_major_minor":125.0}
        ,
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, "ua.json", testing.allocator);
    defer testing.allocator.free(path);

    var location: LoadLocation = .config;
    const pool = try load(testing.allocator, testing.io, path, &location);
    defer pool.deinit();

    var prng: std.Random.DefaultPrng = .init(0x1234);
    var mobile: usize = 0;
    for (0..256) |_| {
        const ua = pool.pick(prng.random());
        if (std.mem.eql(u8, ua, "Mozilla/5.0 Mobile")) {
            mobile += 1;
        } else {
            try testing.expectEqualStrings("Mozilla/5.0 Desktop", ua);
        }
    }
    try testing.expect(mobile > 160 and mobile < 224);
}

test "UserAgentPool: rejects invalid profiles and header data" {
    const testing = std.testing;
    const invalid_profiles: []const ProfileConfig = &.{
        .{ .weight = .{ .integer = 1 } },
        .{ .weight = .{ .integer = 1 }, .min_version = .{ .integer = 125 } },
    };
    var location: LoadLocation = .config;
    try testing.expectError(error.NoMatchingUserAgents, prepare(testing.allocator, invalid_profiles,
        \\{"useragent":"UA","browser_version_major_minor":"125"}
    , &location));
    try testing.expectEqual(@as(usize, 2), location.profile);
    try testing.expectError(error.InvalidUserAgent, prepare(testing.allocator, invalid_profiles,
        \\{"useragent":"UA\r\nInjected: yes"}
    , &location));
    try testing.expectEqual(@as(usize, 1), location.line);
}
