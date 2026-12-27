//! The person's yes before a supervised chat reads or uses a page in their
//! signed-in browser.
//!
//! The bridge (cli/main.zig) looks where the browser is and what a click would
//! do, and asks here before it goes on. The question is an ordinary request for
//! approval in the chat's running turn.
//!
//! - One yes counts for a site (scheme, name and port) in one browser pane until
//!   the turn ends. The first covers reading and pictures; the first click or
//!   typing asks once more.
//! - What can reach further needs a yes of its own each time: a script, sending
//!   a form, password and file fields, opening another site.
//! - A page can send something with any click by a script of its own. Nothing
//!   here can tell, so the card says it.
//! - The words of buttons are the page's. They stand in quotes, and Verde's own
//!   sentences around them name the site.

const std = @import("std");
const builtin = @import("builtin");
const action_gate = @import("action_gate.zig");
const provider_types = @import("../providers/types.zig");

/// `Ask` in, `Reply` out. For the bridge only.
pub const METHOD = "chat.page.yes";
/// Begins the id of every such request. Its texts say what stands on a page.
pub const CALL_ID = "verde-page";

pub const Act = enum { read, picture, click, type, script, open, tab, restart, reset };

/// A call looks this often for its answer.
pub const LOOK_MS = if (builtin.is_test) 20 else 500;

pub const Ask = struct {
    step: enum {
        /// Is there a yes? Else put the question to the person.
        ask,
        /// Is there one? Asks nobody.
        may,
        /// What became of the question.
        look,
        /// The agent stopped waiting.
        withdraw,
    } = .ask,
    /// For `look` and `withdraw`, from the `Reply`.
    turn_id: []const u8 = "",
    call_id: []const u8 = "",

    act: Act = .read,
    /// Where the browser is, "" when it shows nothing.
    url: []const u8 = "",
    workspace_id: []const u8 = "",
    workspace_name: []const u8 = "",
    pane_id: u32 = 0,
    /// The address it is to open.
    opens: ?[]const u8 = null,
    /// What is clicked or typed into, as browser_targeting.js tells it.
    on: ?On = null,
    text: ?[]const u8 = null,
    script: ?[]const u8 = null,

    pub const On = struct {
        kind: []const u8 = "element",
        name: []const u8 = "",
        /// Another site that the click leads to.
        link: ?[]const u8 = null,
        sends: bool = false,
        sends_to: ?[]const u8 = null,
        /// "password" or "file".
        field: ?[]const u8 = null,
    };
};

pub const Reply = struct {
    state: enum { yes, no, waits, gone, refused } = .refused,
    /// It went without a question.
    given: bool = false,
    /// The yes is for the page at exactly this address, not for the site.
    exact: bool = false,
    turn_id: []const u8 = "",
    call_id: []const u8 = "",
    /// Stands for the schedule the person is asked about. The call names it
    /// after the yes, and does nothing when it is another by then.
    shown: []const u8 = "",
    /// Why, for `refused`.
    text: []const u8 = "",
};

pub const SAID_NO = "The user said no. Nothing was done. Don't try to get there another way. Ask them what to do instead.";
pub const NOBODY = "Nobody answered in time, so nothing was done, and the question is gone again. Tell the user that you need their yes in Verde for this, then call this tool again.";
pub const GONE = "The question to the user is gone, because this turn was stopped or is over. Nothing was done.";
pub const CHANGED = "The page kept changing while the user was asked, so nothing was done. Look at the page again before you go on.";
pub const UNREAD = "This didn't work, and Verde can't say more, because the user hasn't let this chat read the page. Read it with inspect_browser_page first. Nothing was done.";
pub const NO_BROWSER = "No browser is open here. Open one with open_browser first.";
/// Stands where another agent would read what a question says.
pub const HIDDEN = "Verde asks about a page in the browser.";

/// A yes for a site.
pub const Yes = struct {
    workspace_id: []const u8,
    pane_id: u32,
    site: []const u8,
    /// Clicking and typing too, not only reading.
    acts: bool,

    pub fn dupe(self: Yes, arena: std.mem.Allocator) error{OutOfMemory}!Yes {
        return .{ .workspace_id = try arena.dupe(u8, self.workspace_id), .pane_id = self.pane_id, .site = try arena.dupe(u8, self.site), .acts = self.acts };
    }
};

/// What the person said yes to in one turn.
pub const Given = struct {
    list: std.ArrayList(Yes) = .empty,

    pub fn covers(self: *const Given, wanted: Yes) bool {
        for (self.list.items) |yes| {
            if (yes.pane_id != wanted.pane_id or !std.mem.eql(u8, yes.workspace_id, wanted.workspace_id) or !std.mem.eql(u8, yes.site, wanted.site)) continue;
            if (yes.acts or !wanted.acts) return true;
        }
        return false;
    }

    pub fn add(self: *Given, allocator: std.mem.Allocator, yes: Yes) error{OutOfMemory}!void {
        if (self.covers(yes)) return;
        try self.list.ensureUnusedCapacity(allocator, 1);
        const workspace_id = try allocator.dupe(u8, yes.workspace_id);
        errdefer allocator.free(workspace_id);
        self.list.appendAssumeCapacity(.{ .workspace_id = workspace_id, .pane_id = yes.pane_id, .site = try allocator.dupe(u8, yes.site), .acts = yes.acts });
    }

    pub fn clear(self: *Given, allocator: std.mem.Allocator) void {
        for (self.list.items) |yes| {
            allocator.free(yes.workspace_id);
            allocator.free(yes.site);
        }
        self.list.clearRetainingCapacity();
    }

    pub fn deinit(self: *Given, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.list.deinit(allocator);
    }
};

pub const Need = union(enum) {
    /// The browser shows nothing.
    none,
    refused: []const u8,
    /// A yes for the site, which may be there already.
    site: Yes,
    /// A yes of its own each time.
    once: struct {
        /// Unless this one is there: the address lies on that site.
        unless: ?Yes = null,
        /// What the yes opens besides.
        then: ?Yes = null,
    },
};

/// Whether the browser shows nothing.
pub fn isEmpty(url: []const u8) bool {
    return url.len == 0 or std.mem.eql(u8, url, "about:blank");
}

/// Strings lie in `arena` or in `ask`.
pub fn need(arena: std.mem.Allocator, ask: Ask, facts: action_gate.Facts) error{OutOfMemory}!Need {
    const empty = isEmpty(ask.url);
    if (!empty and action_gate.isOwnPage(ask.url, facts)) return .{ .refused = action_gate.OWN_PAGE };
    const here = if (empty) null else (try siteAlloc(arena, ask.url)) orelse return .{ .refused = action_gate.NOT_WEB };
    const on: Ask.On = ask.on orelse .{};
    for ([_]?[]const u8{ ask.opens, on.link, on.sends_to }) |address| {
        const url = address orelse continue;
        if (!action_gate.isWebAddress(url)) return .{ .refused = action_gate.ADDRESS };
        if (action_gate.isOwnPage(url, facts)) return .{ .refused = action_gate.OWN_PAGE };
    }
    if (ask.act == .script or on.sends or on.field != null) return .{ .once = .{} };
    if (ask.opens orelse on.link) |url| {
        const there = (try siteAlloc(arena, url)) orelse return .{ .refused = action_gate.ADDRESS };
        // On the same site it is like a click there.
        if (here == null or !std.mem.eql(u8, there, here.?)) {
            var yes: Yes = .{ .workspace_id = ask.workspace_id, .pane_id = ask.pane_id, .site = there, .acts = true };
            // A click is on this page as well.
            const unless: ?Yes = if (on.link == null) yes else null;
            yes.acts = false;
            return .{ .once = .{ .unless = unless, .then = yes } };
        }
    }
    const site = here orelse return .none;
    return .{ .site = .{ .workspace_id = ask.workspace_id, .pane_id = ask.pane_id, .site = site, .acts = ask.act != .read and ask.act != .picture } };
}

/// Scheme, name and port of a web address as every spelling of them has them,
/// or null for anything else.
pub fn siteAlloc(arena: std.mem.Allocator, url: []const u8) error{OutOfMemory}!?[]const u8 {
    if (!action_gate.isWebAddress(url)) return null;
    const site = action_gate.Site.parse(url) orelse return null;
    const secure = !std.ascii.startsWithIgnoreCase(std.mem.trim(u8, url, &std.ascii.whitespace), "http://");
    const host = try std.ascii.allocLowerString(arena, site.host);
    const scheme = if (secure) "https" else "http";
    if (site.port == @as(u16, if (secure) 443 else 80)) return try std.fmt.allocPrint(arena, "{s}://{s}", .{ scheme, host });
    return try std.fmt.allocPrint(arena, "{s}://{s}:{d}", .{ scheme, host, site.port });
}

/// Whether two addresses lie on the same site. For the desktop app, right when
/// it takes a picture.
pub fn sameSite(allocator: std.mem.Allocator, a: []const u8, b: []const u8) error{OutOfMemory}!bool {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return std.mem.eql(u8, (try siteAlloc(arena, a)) orelse return false, (try siteAlloc(arena, b)) orelse return false);
}

pub const Asker = struct {
    agent: []const u8,
    /// Verde goes by which chat it could be, not by proof.
    unproven: bool = false,
    /// The computer the browser is on.
    computer: []const u8 = "",
};

/// What the card says. `wanted` is `.site` or `.once`.
pub fn card(arena: std.mem.Allocator, ask: Ask, wanted: Need, asker: Asker) error{OutOfMemory}!provider_types.ApprovalDetails {
    const print = std.fmt.allocPrint;
    const on: Ask.On = ask.on orelse .{};
    var notes: std.ArrayList([]const u8) = .empty;
    const place = if (asker.computer.len > 0)
        try print(arena, "your browser on this computer ({s}), workspace \"{s}\"", .{ asker.computer, ask.workspace_name })
    else
        try print(arena, "your browser on this computer, workspace \"{s}\"", .{ask.workspace_name});
    if (isEmpty(ask.url))
        try notes.append(arena, try print(arena, "In {s}. You may be signed in there.", .{place}))
    else
        try notes.append(arena, try print(arena, "Page: {s} in {s}. You may be signed in there.", .{ ask.url, place }));
    if (on.sends) try notes.append(arena, if (on.sends_to) |url| try print(arena, "With a yes the form goes to {s} right away.", .{url}) else "The page itself decides where this goes.");
    switch (wanted) {
        .site => |yes| try notes.append(arena, if (yes.acts)
            try print(arena, "With a yes {s} may click and send anything on {s} until this turn ends, and read it. Pictures can also show parts from other sites.", .{ asker.agent, yes.site })
        else
            try print(arena, "With a yes {s} may read everything on {s} until this turn ends. Pictures can also show parts from other sites.", .{ asker.agent, yes.site })),
        .once => |once| {
            try notes.append(arena, "The yes counts for this one time.");
            if (once.then) |yes| try notes.append(arena, try print(arena, "{s} may then also read everything on {s} until this turn ends. Pictures can also show parts from other sites.", .{ asker.agent, yes.site }));
        },
        else => {},
    }
    if (on.name.len > 0) try notes.append(arena, "The words in quotes come from the page.");
    if (asker.unproven) try notes.append(arena, "Verde can't tell which program asks. It may be another one than this chat's.");

    var details: provider_types.ApprovalDetails = .{
        .agent = asker.agent,
        .kind = .tool,
        .asks = "wants to use your browser",
        .notes = notes.items,
        // A lock screen can show it.
        .push = "use your browser (open to see what for)",
    };
    if (ask.act == .script) {
        details.kind = .command;
        details.asks = "wants to run a script in your browser";
        details.command = ask.script orelse "";
        return details;
    }
    const target = if (on.name.len > 0) try print(arena, "{s}\"{s}\"", .{
        if (on.field) |field| (if (std.mem.eql(u8, field, "password")) "the password field " else "the file field ") else "",
        on.name,
    }) else if (on.field) |field|
        try print(arena, "a {s} field without a name", .{field})
    else
        try print(arena, "{s} {s} without a name", .{ if (std.mem.eql(u8, on.kind, "element")) "an" else "a", on.kind });
    details.name = switch (ask.act) {
        .read => "Read this page",
        .picture => "Take a picture of this page",
        .script => unreachable,
        .open => try print(arena, "Open {s}", .{ask.opens orelse ""}),
        .tab => try print(arena, "Open {s} in a new tab", .{ask.opens orelse ""}),
        .restart => "Restart the browser and load this page again",
        .reset => "Reset the browser. The page is closed",
        .click => try print(arena, "Click {s}{s}{s}{s}", .{ target, if (on.sends) " and send the form" else "", if (on.link != null) ", which opens " else "", on.link orelse "" }),
        .type => try print(arena, "Type into {s}{s}", .{ target, if (on.sends) " and send it" else "" }),
    };
    if (ask.text) |text| {
        var input: std.json.ObjectMap = .empty;
        try input.put(arena, "text", .{ .string = text });
        details.input = .{ .object = input };
    }
    return details;
}

/// Leaves out what such a question says, for an agent that needs a yes itself
/// before it reads a page.
pub fn hideQuestions(arena: std.mem.Allocator, value: *std.json.Value) error{OutOfMemory}!void {
    switch (value.*) {
        .array => |items| for (items.items) |*item| try hideQuestions(arena, item),
        .object => |*object| {
            if (object.get("call_id")) |id| if (id == .string and std.mem.startsWith(u8, id.string, CALL_ID)) {
                var hidden: std.json.ObjectMap = .empty;
                // Which one it is, so that it can be told from others.
                for ([_][]const u8{ "turn_id", "call_id", "seq", "kind" }) |name| if (object.get(name)) |field| {
                    if (field == .string or field == .integer or field == .number_string) try hidden.put(arena, name, field);
                };
                for ([_][]const u8{ "title", "body" }) |name| try hidden.put(arena, name, .{ .string = HIDDEN });
                value.* = .{ .object = hidden };
                return;
            };
            for (object.keys(), object.values()) |name, *item| {
                if (std.mem.startsWith(u8, name, CALL_ID)) {
                    var hidden: std.json.ObjectMap = .empty;
                    try hidden.put(arena, "message", .{ .string = HIDDEN });
                    item.* = .{ .object = hidden };
                } else try hideQuestions(arena, item);
            }
        },
        else => {},
    }
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const T = struct {
    fn ask(act: Act, url: []const u8) Ask {
        return .{ .act = act, .url = url, .workspace_id = "ws", .workspace_name = "project", .pane_id = 7 };
    }
    fn has(text: []const u8, part: []const u8) !void {
        errdefer std.debug.print("\"{s}\" is missing in: {s}\n", .{ part, text });
        try testing.expect(std.mem.indexOf(u8, text, part) != null);
    }
    /// All that the person reads, in one text.
    fn shown(arena: std.mem.Allocator, question: Ask) ![]const u8 {
        const wanted = try need(arena, question, .{});
        const built = try @import("approval_request.zig").build(arena, .{ .call_id = CALL_ID, .details = try card(arena, question, wanted, .{ .agent = "Codex", .computer = "desk" }) });
        try testing.expect(built.view.whole);
        // Nothing of the page on a lock screen, and no yes from there.
        try testing.expectEqualStrings("use your browser (open to see what for)", built.push);
        try testing.expect(!built.push_whole);
        return std.fmt.allocPrint(arena, "{s}\n{s}\n{s}", .{ built.title, built.view.text, try std.mem.join(arena, "\n", built.view.notes) });
    }
};

test "a site is its scheme, name and port, however the address is written" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "https://A.example/x?y#z", "https://a.example" },
        .{ "a.example", "https://a.example" },
        .{ "https://a.example:443/", "https://a.example" },
        .{ "HTTP://a.example:80", "http://a.example" },
        .{ "http://a.example:443", "http://a.example:443" },
        .{ "https://good.example@evil.example/", "https://evil.example" },
        .{ "https://evil.example\\@good.example/", "https://evil.example" },
        .{ "http://[::1]:3000/a", "http://[::1]:3000" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqualStrings(case[1], (try siteAlloc(arena, case[0])).?);
    }
    for ([_][]const u8{ "", "about:blank", "javascript:1", "file:///a", "data:text/html,a" }) |url| try testing.expect(try siteAlloc(arena, url) == null);
    try testing.expect(try sameSite(testing.allocator, "https://a.example/1", "https://a.example/2"));
    for ([_][]const u8{ "http://a.example", "https://a.example:8443", "https://b.a.example", "", "about:blank" }) |url| {
        try testing.expect(!try sameSite(testing.allocator, "https://a.example", url));
    }
    try testing.expect(!try sameSite(testing.allocator, "about:blank", "about:blank"));
}

test "what needs a yes for the site, and what needs its own each time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = "https://a.example/list";
    var question = T.ask(.read, page);
    try testing.expectEqualDeep(Need{ .site = .{ .workspace_id = "ws", .pane_id = 7, .site = "https://a.example", .acts = false } }, try need(arena, question, .{}));
    question.act = .click;
    question.on = .{ .kind = "button", .name = "Next" };
    try testing.expect((try need(arena, question, .{})).site.acts);
    // Each of these for itself, without anything more.
    for ([_]Ask.On{ .{ .sends = true, .sends_to = page }, .{ .sends = true }, .{ .field = "password" }, .{ .field = "file" } }) |on| {
        question.on = on;
        try testing.expectEqualDeep(Need{ .once = .{} }, try need(arena, question, .{}));
    }
    question = T.ask(.script, page);
    try testing.expectEqualDeep(Need{ .once = .{} }, try need(arena, question, .{}));
    // Another site: with its address, and then it may be read.
    question = T.ask(.open, page);
    question.opens = "https://b.example/?q=1";
    const opened = (try need(arena, question, .{})).once;
    try testing.expectEqualStrings("https://b.example", opened.then.?.site);
    try testing.expect(!opened.then.?.acts and opened.unless.?.acts);
    question.opens = "https://a.example/2";
    try testing.expect((try need(arena, question, .{})).site.acts);
    question.url = "";
    try testing.expect(try need(arena, question, .{}) == .once);
    question = T.ask(.click, page);
    question.on = .{ .kind = "link", .name = "Docs", .link = "https://b.example/" };
    try testing.expect((try need(arena, question, .{})).once.unless == null);
    // Nothing is there to be read or clicked.
    try testing.expectEqual(Need.none, try need(arena, T.ask(.read, "about:blank"), .{}));
    try testing.expect(try need(arena, T.ask(.script, "about:blank"), .{}) == .once);

    for ([_]struct { Ask, []const u8 }{
        .{ T.ask(.read, "http://localhost:7420/"), action_gate.OWN_PAGE },
        .{ T.ask(.read, "about:srcdoc"), action_gate.NOT_WEB },
        .{ .{ .act = .click, .url = page, .on = .{ .link = "http://localhost:7420/" } }, action_gate.OWN_PAGE },
        .{ .{ .act = .click, .url = page, .on = .{ .sends = true, .sends_to = "http://localhost:7420/" } }, action_gate.OWN_PAGE },
        .{ .{ .act = .click, .url = page, .on = .{ .link = "mailto:a@b" } }, action_gate.ADDRESS },
        .{ .{ .act = .open, .url = page, .opens = "file:///a" }, action_gate.ADDRESS },
    }) |case| try testing.expectEqualStrings(case[1], (try need(arena, case[0], .{})).refused);
}

test "a yes counts for its site, its pane and what was asked" {
    const allocator = testing.allocator;
    var given: Given = .{};
    defer given.deinit(allocator);
    const reading: Yes = .{ .workspace_id = "ws", .pane_id = 7, .site = "https://a.example", .acts = false };
    var acting = reading;
    acting.acts = true;
    try given.add(allocator, reading);
    try testing.expect(given.covers(reading) and !given.covers(acting));
    try given.add(allocator, acting);
    try testing.expect(given.covers(reading) and given.covers(acting));
    for ([_]Yes{
        .{ .workspace_id = "other", .pane_id = 7, .site = "https://a.example", .acts = false },
        .{ .workspace_id = "ws", .pane_id = 8, .site = "https://a.example", .acts = false },
        .{ .workspace_id = "ws", .pane_id = 7, .site = "http://a.example", .acts = false },
        .{ .workspace_id = "ws", .pane_id = 7, .site = "https://a.example:8443", .acts = false },
    }) |other| try testing.expect(!given.covers(other));
    given.clear(allocator);
    try testing.expect(!given.covers(reading));
}

test "the card names the page, whose browser it is, and what a yes lets happen" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var question = T.ask(.click, "https://bank.example/accounts");
    question.on = .{ .kind = "button", .name = "Delete account" };
    try testing.expectEqualStrings(
        \\Codex wants to use your browser
        \\Click "Delete account"
        \\Page: https://bank.example/accounts in your browser on this computer (desk), workspace "project". You may be signed in there.
        \\With a yes Codex may click and send anything on https://bank.example until this turn ends, and read it. Pictures can also show parts from other sites.
        \\The words in quotes come from the page.
    , try T.shown(arena, question));
    question.on = .{ .kind = "button", .name = "Save", .sends = true, .sends_to = "https://other.example/in" };
    const sent = try T.shown(arena, question);
    for ([_][]const u8{ "Click \"Save\" and send the form", "With a yes the form goes to https://other.example/in right away.", "The yes counts for this one time." }) |part| try T.has(sent, part);
    question.on = .{ .kind = "link", .link = "https://b.example/?code=1" };
    const linked = try T.shown(arena, question);
    for ([_][]const u8{ "Click a link without a name, which opens https://b.example/?code=1", "read everything on https://b.example" }) |part| try T.has(linked, part);
    question = T.ask(.type, "https://bank.example/");
    question.on = .{ .kind = "field", .name = "PIN", .field = "password" };
    question.text = "12\n34";
    const typed = try T.shown(arena, question);
    for ([_][]const u8{ "Type into the password field \"PIN\"", "12\\n34" }) |part| try T.has(typed, part);
    question = T.ask(.script, "https://bank.example/");
    question.script = "return document.title;";
    const script = try T.shown(arena, question);
    for ([_][]const u8{ "Codex wants to run a script in your browser", "return document.title;", "Page: https://bank.example/" }) |part| try T.has(script, part);
    question = T.ask(.open, "");
    question.opens = "https://good.example@evil.example/";
    try T.has(try T.shown(arena, question), "read everything on https://evil.example until");
    try T.has(try T.shown(arena, T.ask(.read, "https://bank.example/")), "Read this page");
}

test "another agent learns that such a question waits, and not what it says" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var answer = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"pending_approval":{"turn_id":"t","call_id":"verde-page#ab","title":"tulip","body":"tulip","request":{"text":"tulip"},"new":"tulip"},"tasks":[{"inputRequests":{"verde-page#2#ab":{"params":{"message":"tulip"}}}}],"other":{"call_id":"call-1","body":"ls"}}
    , .{});
    try hideQuestions(arena, &answer);
    const text = try std.json.Stringify.valueAlloc(arena, answer, .{});
    try testing.expect(std.mem.indexOf(u8, text, "tulip") == null);
    for ([_][]const u8{ "\"turn_id\":\"t\"", "verde-page#ab", "verde-page#2#ab", "\"body\":\"ls\"" }) |part| try T.has(text, part);
}
