//! Golden projections and cases ported from web markdown_security/highlight tests.
const std = @import("std");
const rendering = @import("rendering.zig");
const host = @import("host.zig");
const abi = @import("root.zig");
const Node = rendering.markdown.Node;
const expect = std.testing.expect;
const eql = std.testing.expectEqualStrings;
const config =
    \\{"api_version":1,"host_id":"render-test","label":"Render","https_url":null,"wss_url":null,"client_revision":1,"session_nonce":"0123456789abcdef0123456789abcdef","jitter_seed":7}
;

fn golden(a: std.mem.Allocator, expected: []const u8, value: anytype) !void {
    const actual = try std.json.Stringify.valueAlloc(a, value, .{});
    try eql(std.mem.trim(u8, expected, "\n"), actual);
}

fn find(nodes: []const Node, kind: []const u8) ?Node {
    for (nodes) |node| {
        if (rendering.eq(node.kind, kind)) return node;
        if (find(node.children, kind)) |child| return child;
    }
    return null;
}

// Mobile app tests decode verbatim copies of this golden (see mobile_android d07 fixtures).
test "diff golden matches web changed-middle emphasis" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try golden(a, @embedFile("fixtures/render-diff.json"), try rendering.diff.render(a, "--- a/x.ts\n+++ b/x.ts\n@@ -1 +1 @@\n-const a = 1;\n+const a = 2;\n"));
}

test "web raw HTML and javascript security fixtures stay inert" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "<script>globalThis.pwned = true</script>\n<img src=\"/safe.png\" onerror=\"globalThis.pwned = true\">\n<svg onload=\"globalThis.pwned = true\"><circle /></svg>";
    const result = try rendering.markdown.render(a, source);
    try expect(find(result.nodes, "image") == null);
    try expect(find(result.nodes, "link") == null);
    try eql("<script>globalThis.pwned = true</script>", find(result.nodes, "text").?.text.?);
    const unsafe_link = try rendering.markdown.render(a, "<a href=\"javascript:alert(1)\">raw</a> [markdown](javascript:alert(2))");
    try expect(find(unsafe_link.nodes, "link").?.url == null);
    const inert = try rendering.markdown.render(a, "<img src=x onerror=alert(1)>");
    try eql("<img src=x onerror=alert(1)>", find(inert.nodes, "text").?.text.?);
    for ([_][]const u8{ "JAVASCRIPT:alert", "data:text/html,hi", "//evil.example", "java\nscript:hi" }) |url| {
        const input = try std.fmt.allocPrint(a, "[x]({s})", .{url});
        const parsed = try rendering.markdown.render(a, input);
        if (find(parsed.nodes, "link")) |link| try expect(link.url == null);
    }
}

test "inline code absolute file paths become citations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = find((try rendering.markdown.render(a, "Open `/home/u/mockups/ui-mockup.html` now")).nodes, "code").?;
    try eql("/home/u/mockups/ui-mockup.html", page.text.?);
    try eql("/home/u/mockups/ui-mockup.html", page.citation.?.path);
    const ranged = find((try rendering.markdown.render(a, "`/src/main.zig:10-20`")).nodes, "code").?.citation.?;
    try eql("/src/main.zig", ranged.path);
    try expect(ranged.line.? == 10 and ranged.end_line.? == 20);
    const rel_line = find((try rendering.markdown.render(a, "`./src/main.zig:42`")).nodes, "code").?.citation.?;
    try eql("src/main.zig", rel_line.path);
    try expect(rel_line.line.? == 42);
    // Exhaustive positive/negative path rules live in shared/file_citation.zig.
    try expect(find((try rendering.markdown.render(a, "`ls -la`")).nodes, "code").?.citation == null);
}

fn framed(a: std.mem.Allocator, path: []const u8, patch: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "FILE\t{d}\t1\t1\t{d}\n{s}{s}", .{ path.len, patch.len, path, patch });
}

test "web V2 byte framing Unicode tabs newlines multiple files and empty patches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = "@@ -1 +1 @@\n-say \"hello\" 😀 there friend\n+say \"hello\" 😁 there friend\n";
    const path = "dir/é\t😀\n.ts";
    const text = try std.fmt.allocPrint(a, "VERDE_DIFF_V2\n{s}{s}", .{ try framed(a, path, patch), try framed(a, "empty.ts", "") });
    const diff = try rendering.diff.render(a, text);
    try expect(diff.files.len == 2);
    try eql(path, diff.files[0].new_path.?);
    const lines = diff.files[0].hunks[0].lines;
    try expect(lines[0].old_line == 1 and lines[0].new_line == null);
    try expect(lines[1].old_line == null and lines[1].new_line == 1);
    try eql("😀", lines[0].text[lines[0].spans[0].start..lines[0].spans[0].end]);
    try eql("😁", lines[1].text[lines[1].spans[0].start..lines[1].spans[0].end]);
    try expect(diff.files[1].hunks.len == 0);
    try expect((try rendering.diff.render(a, "VERDE_DIFF_V2\n")).files.len == 0);
    const numeric = try rendering.diff.render(a, "VERDE_DIFF_V2\nFILE\t1e0\t-0\t0x0\t \nx");
    try eql("x", numeric.files[0].new_path.?);
}

test "diff_index locates V2 records that render alone like the whole body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const patch = "@@ -1 +1 @@\n-say \"hello\" 😀 there friend\n+say \"hello\" 😁 there friend\n";
    const path = "dir/é\t😀\n.ts";
    const text = try std.fmt.allocPrint(a, "VERDE_DIFF_V2\n{s}{s}{s}", .{ try framed(a, path, patch), try framed(a, "empty.ts", ""), try framed(a, "b.json", "@@ -1 +1 @@\n-1\n+2\n") });
    const whole = try rendering.diff.render(a, text);
    const index = try rendering.diff.index(a, text);
    try expect(index.files.len == 3 and whole.files.len == 3);
    try eql(path, index.files[0].path);
    try expect(index.files[0].additions == 1 and index.files[0].deletions == 1 and index.files[0].start == "VERDE_DIFF_V2\n".len);
    try eql(patch, text[index.files[0].patch_start..index.files[0].end]);
    try expect(index.files[1].patch_start == index.files[1].end and index.files[2].end == text.len);
    for (index.files, whole.files) |entry, file| {
        try expect(entry.start < entry.patch_start and entry.patch_start <= entry.end);
        const alone = try rendering.diff.render(a, try std.fmt.allocPrint(a, "VERDE_DIFF_V2\n{s}", .{text[entry.start..entry.end]}));
        try golden(a, try std.json.Stringify.valueAlloc(a, file, .{}), alone.files[0]);
    }
    try expect((try rendering.diff.index(a, "VERDE_DIFF_V2\n")).files.len == 0);
    for ([_][]const u8{ "@@ -1 +1 @@\n-a\n+b\n", "VERDE_DIFF_V2\nFILE\t1\t0\t0\t1\nx", "VERDE_DIFF_V2\nFILE\t1\t0\t0\t0\né" }) |bad|
        try std.testing.expectError(error.InvalidInput, rendering.diff.index(a, bad));
}

test "malformed V2 and diff counters fail instead of returning partial data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "VERDE_DIFF_V2\nFILE\t1\t0\t0\t1\nx",        "VERDE_DIFF_V2\nFILE\t1\t-1\t0\t0\nx",
        "VERDE_DIFF_V2\nFILE\t1\t0\t0\t0\textra\nx", "VERDE_DIFF_V2\nFILE\t9007199254740992\t0\t0\t0\n",
        "VERDE_DIFF_V2\nFILE\t1\t0\t0\t0\né",
        "VERDE_DIFF_V2\nFILE",                       "not a diff",
        "@@ -1,2 +1 @@\n-a\n+b\n",                   "@@ -0 +1 @@\n-a\n+b\n",
        "@@ broken @@\n",
    }) |text| try std.testing.expectError(error.InvalidInput, rendering.diff.render(a, text));
    try std.testing.expectError(error.ResourceLimit, rendering.diff.render(a, "@@ -18446744073709551615 +1 @@\n-a\n+b\n"));
}

test "query errors budgets purity and ABI ownership" {
    var h = try host.Host.init(std.testing.allocator, config);
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const revision = h.state.revision;
    for ([_][]const u8{
        "{\"utility\":\"diff\",\"text\":\"bad\"}",
        "{\"utility\":\"highlight\",\"text\":\"x\"}",
    }) |selector| {
        const reply = try host.parse(a, try h.query(selector, a));
        try eql("invalid_input", reply.object.get("error").?.object.get("code").?.string);
        try expect(reply.object.get("data").? == .null);
    }
    const long = try a.alloc(u8, rendering.MAX_TEXT + 1);
    @memset(long, 'x');
    const request = try std.json.Stringify.valueAlloc(a, .{ .utility = "markdown", .text = long }, .{});
    const limited = try host.parse(a, try h.query(request, a));
    try eql("resource_limit", limited.object.get("error").?.object.get("code").?.string);
    var buf: abi.Buf = .{};
    const selector = "{\"utility\":\"markdown\",\"text\":\"# hello\"}";
    try expect(abi.vcHostQuery(&h, selector.ptr, selector.len, &buf) == 0);
    defer abi.vcBufFree(buf);
    try expect(buf.len > 0 and buf.ptr.?[0] == '{');
    try expect(h.state.revision == revision and h.state.pending.len == 0);
}

test "highlight covers the languages the desktop file viewer colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig_spans = (try rendering.highlight(a, "const std = @import(\"std\"); // hi", "zig")).spans;
    try expect(hasKind(zig_spans, "keyword") and hasKind(zig_spans, "string") and hasKind(zig_spans, "comment"));
    // Line-based languages stop a comment at its newline instead of coloring the rest of the file.
    const file = "//! module doc\nconst std = @import(\"std\");\n";
    const file_spans = (try rendering.highlight(a, file, "zig")).spans;
    try expect(file_spans.len > 1 and file_spans[0].end == "//! module doc".len);
    try expect(hasKind(file_spans, "keyword") and hasKind(file_spans, "string"));
    for (file_spans) |span| try expect(span.end <= file.len);
    const py_spans = (try rendering.highlight(a, "x = \"s\"  # note\n", "py")).spans;
    try expect(hasKind(py_spans, "string"));
    try expect((try rendering.highlight(a, "const x = 1;", "javascript")).spans.len > 0);
    try expect((try rendering.highlight(a, "# Title", "md")).spans.len == 0);
    try expect((try rendering.highlight(a, "plain words", "txt")).spans.len == 0);
}

fn hasKind(spans: []const rendering.Span, kind: []const u8) bool {
    for (spans) |span| if (rendering.eq(span.kind, kind)) return true;
    return false;
}

test "streaming markdown holds unstable syntax and styles unclosed emphasis via stateless vc_render_query" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Unclosed bold gets optimistic strong styling when streaming=true.
    const bold = try rendering.markdown.renderOptions(a, "Hello **world", true);
    try expect(find(bold.nodes, "strong") != null);

    // Incomplete link tail is held back while streaming instead of flashing raw `[label](ht`.
    const partial_link = try rendering.markdown.renderOptions(a, "Check [docs](https://ex", true);
    const para = find(partial_link.nodes, "paragraph").?;
    const txt = find(para.children, "text").?.text.?;
    try eql("Check ", txt);

    // Final non-streaming render keeps full text.
    const committed = try rendering.markdown.renderOptions(a, "Check [docs](https://example.com)", false);
    try expect(find(committed.nodes, "link") != null);

    // Stateless C ABI works without any host instance.
    var buf: abi.Buf = .{};
    const req = "{\"utility\":\"markdown\",\"text\":\"**live\",\"streaming\":true}";
    try expect(abi.vcRenderQuery(req.ptr, req.len, &buf) == 0);
    defer abi.vcBufFree(buf);
    const parsed = try host.parse(a, buf.ptr.?[0..buf.len]);
    try expect(parsed.object.get("error").? == .null);
    const nodes = parsed.object.get("data").?.object.get("nodes").?.array.items;
    try expect(nodes.len == 1);
}

test "markdown and stateless render queries support companion and chat mentions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const md = try rendering.markdown.render(
        a,
        "Ask @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=companion-thread-1&host=rt_mac) about @[Fix pins](chat:ws_1/th_2).",
    );
    const para = find(md.nodes, "paragraph").?;
    try expect(para.children.len == 5);
    try eql("Ask ", para.children[0].text.?);
    try eql("link", para.children[1].kind);
    try eql("@Moss", para.children[1].text.?);
    try expect(para.children[1].url == null);
    const comp = para.children[1].mention.?;
    try expect(comp.kind == .companion);
    try eql("cmp_1", comp.companion_id.?);
    try eql("verde-companions", comp.workspace_id);
    try eql("companion-thread-1", comp.thread_id);
    try eql("rt_mac", comp.host.?);

    try eql(" about ", para.children[2].text.?);
    try eql("link", para.children[3].kind);
    try eql("@Fix pins", para.children[3].text.?);
    const chat_ref = para.children[3].mention.?;
    try expect(chat_ref.kind == .chat);
    try eql("ws_1", chat_ref.workspace_id);
    try eql("th_2", chat_ref.thread_id);
    try expect(chat_ref.host == null);

    try eql(".", para.children[4].text.?);

    // Stateless `mention_search` via vc_render_query.
    var search_buf: abi.Buf = .{};
    const search_req =
        \\{"utility":"mention_search","query":"mo","companions":[{"id":"cmp_1","title":"Moss","thread_id":"ct_1","host_id":"mac","host_runtime_id":"rt_mac","host_label":"Mac mini","last_active_ms":500}],"chats":[{"workspace_id":"ws_1","workspace_label":"verde","thread_id":"th_1","title":"Mobile fixes","last_active_ms":900}],"files":[{"path":"src/model.zig","relative_path":"src/model.zig","file_name":"model.zig"}]}
    ;
    try expect(abi.vcRenderQuery(search_req.ptr, search_req.len, &search_buf) == 0);
    defer abi.vcBufFree(search_buf);
    const search_json = try host.parse(a, search_buf.ptr.?[0..search_buf.len]);
    try expect(search_json.object.get("error").? == .null);
    const items = search_json.object.get("data").?.object.get("items").?.array.items;
    try expect(items.len == 3);
    try eql("companion", items[0].object.get("kind").?.string);
    try eql("chat", items[1].object.get("kind").?.string);
    try eql("file", items[2].object.get("kind").?.string);

    // Stateless `mention_expand` via vc_render_query.
    var expand_buf: abi.Buf = .{};
    const expand_req =
        \\{"utility":"mention_expand","draft":"Ask @Moss","chips":[{"placeholder":"@Moss","ref":{"kind":"companion","title":"Moss","companion_id":"cmp_1","workspace_id":"verde-companions","thread_id":"ct_1","host":null}}]}
    ;
    try expect(abi.vcRenderQuery(expand_req.ptr, expand_req.len, &expand_buf) == 0);
    defer abi.vcBufFree(expand_buf);
    const expand_json = try host.parse(a, expand_buf.ptr.?[0..expand_buf.len]);
    try expect(expand_json.object.get("error").? == .null);
    try eql(
        "Ask @[Moss](companion:cmp_1?workspace_id=verde-companions&local_thread_id=ct_1)",
        expand_json.object.get("data").?.object.get("text").?.string,
    );
}
