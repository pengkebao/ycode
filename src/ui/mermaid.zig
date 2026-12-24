//! Mermaid → compact Unicode rendering for markdown code blocks (pi-rust
//! crates/rpi-tui/src/mermaid.rs). Terminals have no portable Mermaid canvas,
//! so the renderer keeps the useful structure of the two most common diagram
//! kinds as aligned text and falls back to the source for everything else:
//!
//! - flowchart / graph: one row per edge, `A ──▶ B`, with the edge label in
//!   parentheses (`A ──▶ (yes) B`); node shapes ([…], (…), {{…}}, ((…))) are
//!   unwrapped to their label, and a node first seen with a label keeps it
//!   when later edges refer to it by identifier alone.
//! - sequenceDiagram: one row per message, `Alice ──▶ Bob: hello`.
//!
//! Anything else (pie, gantt, erDiagram, classDiagram, …) renders nothing and
//! the caller shows the source block. Unsupported flowchart constructs
//! (subgraph, class/style/linkStyle, `&` chains) are skipped, not fatal.

const std = @import("std");

pub const Diagram = enum { flowchart, sequence, other };

/// The diagram kind of a mermaid source. The first non-empty, non-comment
/// line decides; anything unrecognised is `.other`.
pub fn classify(src: []const u8) Diagram {
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '%') continue;
        if (startsWithWord(line, "graph")) return .flowchart;
        if (startsWithWord(line, "flowchart")) return .flowchart;
        if (startsWithWord(line, "sequencediagram")) return .sequence;
        return .other;
    }
    return .other;
}

/// `line` starts with the (case-insensitive) keyword `kw` as a whole word:
/// followed by end-of-line, space, tab, or `;`.
fn startsWithWord(line: []const u8, kw: []const u8) bool {
    if (line.len < kw.len) return false;
    if (!std.ascii.eqlIgnoreCase(line[0..kw.len], kw)) return false;
    if (line.len == kw.len) return true;
    return line[kw.len] == ' ' or line[kw.len] == '\t' or line[kw.len] == ';';
}

/// Render the mermaid source into compact Unicode rows. Returns null when
/// the diagram kind is unsupported (caller shows the source instead) or the
/// source has no renderable rows. The caller owns the returned rows.
pub fn render(alloc: std.mem.Allocator, src: []const u8) !?[][]const u8 {
    const kind = classify(src);
    if (kind == .other) return null;

    var rows: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }

    switch (kind) {
        .flowchart => try renderFlow(alloc, src, &rows),
        .sequence => try renderSequence(alloc, src, &rows),
        .other => return null,
    }
    if (rows.items.len == 0) return null;
    return try rows.toOwnedSlice(alloc);
}

/// Free rows returned by `render`.
pub fn freeRows(alloc: std.mem.Allocator, rows: [][]const u8) void {
    for (rows) |r| alloc.free(r);
    alloc.free(rows);
}

// ---- flowchart ----

const Edge = struct {
    left: []const u8,
    arrow: []const u8,
    label: ?[]const u8,
    right: []const u8,
};

/// Edges of a flowchart, plus the identifier → label map so a node that was
/// first written `B[Ready]` and later referenced as bare `B` keeps its label.
const Flow = struct {
    edges: std.ArrayListUnmanaged(Edge),
    labels: std.StringHashMapUnmanaged([]const u8),

    fn deinit(self: *Flow, alloc: std.mem.Allocator) void {
        self.edges.deinit(alloc);
        var it = self.labels.iterator();
        while (it.next()) |e| {
            alloc.free(e.key_ptr.*);
            alloc.free(e.value_ptr.*);
        }
        self.labels.deinit(alloc);
    }
};

fn renderFlow(alloc: std.mem.Allocator, src: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var flow = try parseFlow(alloc, src);
    defer flow.deinit(alloc);

    // Row strings borrow from the parsed edges/labels, which outlive the
    // loop but not this function; copy each row into `out`.
    for (flow.edges.items) |e| {
        const left = labelFor(&flow.labels, e.left);
        const right = labelFor(&flow.labels, e.right);
        if (left.len == 0 or right.len == 0) continue;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, "  ");
        try buf.appendSlice(alloc, left);
        try buf.appendSlice(alloc, " ");
        try buf.appendSlice(alloc, e.arrow);
        if (e.label) |lab| {
            if (lab.len > 0) {
                try buf.appendSlice(alloc, " (");
                try buf.appendSlice(alloc, lab);
                try buf.appendSlice(alloc, ")");
            }
        }
        try buf.appendSlice(alloc, " ");
        try buf.appendSlice(alloc, right);
        try out.append(alloc, try buf.toOwnedSlice(alloc));
    }
}

/// The label to display for a node reference: the identifier's stored label
/// when it was first seen with a shape, otherwise the node's own label.
fn labelFor(labels: *const std.StringHashMapUnmanaged([]const u8), raw: []const u8) []const u8 {
    const id = nodeId(raw);
    if (labels.get(id)) |lab| return lab;
    return nodeLabel(raw);
}

fn parseFlow(alloc: std.mem.Allocator, src: []const u8) !Flow {
    var edges: std.ArrayListUnmanaged(Edge) = .empty;
    var labels = std.StringHashMapUnmanaged([]const u8){};

    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |raw| {
        if (first) {
            first = false;
            continue; // the `graph`/`flowchart` header line
        }
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '%') continue;
        if (isDirective(line)) continue;
        // Only single-edge rows are supported; `A & B --> C` chains and
        // `subgraph` blocks are skipped (the caller still shows the source
        // when nothing renders).
        if (e_hasAmp(line)) continue;
        const e = parseEdge(line) orelse continue;
        try edges.append(alloc, e);
        rememberLabel(alloc, &labels, e.left);
        rememberLabel(alloc, &labels, e.right);
    }
    return .{ .edges = edges, .labels = labels };
}

/// `class`, `style`, `linkStyle`, `subgraph`, `end`, `direction`, `click`.
fn isDirective(line: []const u8) bool {
    const words = [_][]const u8{ "class", "style", "linkstyle", "subgraph", "end", "direction", "click" };
    for (words) |w| {
        if (startsWithWord(line, w)) return true;
    }
    return false;
}

fn e_hasAmp(line: []const u8) bool {
    return std.mem.indexOfScalar(u8, line, '&') != null;
}

/// Record the label of `raw` (e.g. `B[Ready]`) under its identifier (`B`).
fn rememberLabel(alloc: std.mem.Allocator, labels: *std.StringHashMapUnmanaged([]const u8), raw: []const u8) void {
    const id = nodeId(raw);
    const label = nodeLabel(raw);
    if (id.len == 0 or label.len == 0) return;
    if (std.mem.eql(u8, id, label)) return;
    // The key and value are slices of `src`, which outlives the map; the
    // map only ever frees values it owns, so duplicate both. fetchPut
    // replaces an earlier entry for the same identifier and frees its value.
    const key = alloc.dupe(u8, id) catch return;
    const val = alloc.dupe(u8, label) catch {
        alloc.free(key);
        return;
    };
    const prev = labels.fetchPut(alloc, key, val) catch {
        alloc.free(key);
        alloc.free(val);
        return;
    };
    if (prev) |old| alloc.free(old.value);
}

/// One flowchart edge row: `A --> B`, `A -->|label| B`, `A ==> B`, `A -.-> B`,
/// `A --- B`. Returns null when the row has no known connector.
fn parseEdge(line: []const u8) ?Edge {
    const connectors = [_]struct { src: []const u8, arrow: []const u8 }{
        .{ .src = "-.->", .arrow = "╌╌▶" },
        .{ .src = "==>", .arrow = "══▶" },
        .{ .src = "-->", .arrow = "──▶" },
        .{ .src = "---", .arrow = "───" },
    };
    for (connectors) |c| {
        const pos = std.mem.indexOf(u8, line, c.src) orelse continue;
        const left = std.mem.trim(u8, line[0..pos], " \t;");
        var rest = std.mem.trim(u8, line[pos + c.src.len ..], " \t;");
        if (left.len == 0 or rest.len == 0) return null;
        // Standard edge label: `A -->|yes| B`.
        if (rest.len > 0 and rest[0] == '|') {
            const close = std.mem.indexOfScalarPos(u8, rest, 1, '|') orelse return null;
            const label = trimQuotes(std.mem.trim(u8, rest[1..close], " "));
            const right = std.mem.trim(u8, rest[close + 1 ..], " \t;");
            if (right.len == 0) return null;
            return .{ .left = left, .arrow = c.arrow, .label = label, .right = right };
        }
        return .{ .left = left, .arrow = c.arrow, .label = null, .right = rest };
    }
    return null;
}

/// Node identifier: the text before the first shape delimiter. A bare node
/// is both its identifier and its label.
fn nodeId(raw: []const u8) []const u8 {
    const t = trimSemi(raw);
    const end = std.mem.indexOfAny(u8, t, "([{") orelse t.len;
    return std.mem.trim(u8, t[0..end], " ");
}

/// Node label: the text inside the shape delimiters, wrapper punctuation
/// stripped (`A((Start))` → `Start`, `B{Ready?}` → `Ready?`). A bare node
/// labels as itself.
fn nodeLabel(raw: []const u8) []const u8 {
    const t = trimSemi(raw);
    const open = std.mem.indexOfAny(u8, t, "([{") orelse return t;
    const close: u8 = switch (t[open]) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        else => return t,
    };
    const body = t[open + 1 ..];
    const end = std.mem.lastIndexOfScalar(u8, body, close) orelse return t;
    const inner = std.mem.trim(u8, body[0..end], " ");
    if (inner.len == 0) return t;
    return trimWrapPunct(inner);
}

fn trimSemi(raw: []const u8) []const u8 {
    var t = std.mem.trim(u8, raw, " \t");
    t = std.mem.trim(u8, t, ";");
    return std.mem.trim(u8, t, " \t");
}

/// Drop one layer of surrounding quote/paren/bracket punctuation.
fn trimWrapPunct(s: []const u8) []const u8 {
    var t = s;
    while (t.len > 1) {
        const a = t[0];
        const b = t[t.len - 1];
        const pair = (a == '"' and b == '"') or
            (a == '(' and b == ')') or
            (a == '[' and b == ']') or
            (a == '{' and b == '}');
        if (!pair) break;
        t = std.mem.trim(u8, t[1 .. t.len - 1], " ");
    }
    return t;
}

fn trimQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

// ---- sequenceDiagram ----

fn renderSequence(alloc: std.mem.Allocator, src: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var it = std.mem.splitScalar(u8, src, '\n');
    var first = true;
    while (it.next()) |raw| {
        if (first) {
            first = false;
            continue; // the `sequenceDiagram` header line
        }
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '%') continue;
        if (startsWithWord(line, "participant") or startsWithWord(line, "actor")) continue;
        // Message: `A ->> B: text` (also `->`, `-->`, `-->>`).
        const arrow = findSeqArrow(line) orelse continue;
        const left = std.mem.trim(u8, line[0..arrow.pos], " \t");
        var rest = std.mem.trim(u8, line[arrow.pos + arrow.src.len ..], " \t");
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const right = std.mem.trim(u8, rest[0..colon], " \t");
        const msg = if (colon < rest.len) std.mem.trim(u8, rest[colon + 1 ..], " ") else "";
        if (left.len == 0 or right.len == 0) continue;

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, "  ");
        try buf.appendSlice(alloc, left);
        try buf.appendSlice(alloc, " ");
        try buf.appendSlice(alloc, arrow.arrow);
        try buf.appendSlice(alloc, " ");
        try buf.appendSlice(alloc, right);
        if (msg.len > 0) {
            try buf.appendSlice(alloc, ": ");
            try buf.appendSlice(alloc, msg);
        }
        try out.append(alloc, try buf.toOwnedSlice(alloc));
    }
}

const SeqArrow = struct { src: []const u8, arrow: []const u8, pos: usize };

fn findSeqArrow(line: []const u8) ?SeqArrow {
    const candidates = [_]struct { src: []const u8, arrow: []const u8 }{
        .{ .src = "-->>", .arrow = "──▶" },
        .{ .src = "->>", .arrow = "──▶" },
        .{ .src = "-->", .arrow = "──▶" },
        .{ .src = "->", .arrow = "──▶" },
    };
    for (candidates) |c| {
        if (std.mem.indexOf(u8, line, c.src)) |pos| {
            return .{ .src = c.src, .arrow = c.arrow, .pos = pos };
        }
    }
    return null;
}

// ---- tests ----

const testing = std.testing;

fn stripRows(alloc: std.mem.Allocator, rows: [][]const u8) ![]u8 {
    // Join rows with \n for assertion convenience; the caller frees.
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (rows, 0..) |r, i| {
        if (i > 0) try buf.appendSlice(alloc, "\n");
        try buf.appendSlice(alloc, r);
    }
    return buf.toOwnedSlice(alloc);
}

test "classify: graph and flowchart are flowcharts" {
    try testing.expectEqual(Diagram.flowchart, classify("graph TD\nA-->B"));
    try testing.expectEqual(Diagram.flowchart, classify("flowchart LR\nA-->B"));
    try testing.expectEqual(Diagram.flowchart, classify("  flowchart TD"));
}

test "classify: sequenceDiagram" {
    try testing.expectEqual(Diagram.sequence, classify("sequenceDiagram\nA->>B: hi"));
}

test "classify: unknown diagrams and comments" {
    try testing.expectEqual(Diagram.other, classify("pie\n  \"A\" : 50"));
    try testing.expectEqual(Diagram.other, classify("%% just a comment\npie\n"));
    try testing.expectEqual(Diagram.other, classify(""));
    try testing.expectEqual(Diagram.flowchart, classify("%% comment first\ngraph TD\nA-->B"));
}

test "flowchart: shapes unwrap to labels, bare refs keep the first label" {
    const rows = (try render(testing.allocator,
        "flowchart TD\nA((Start)) --> B{Ready?}\nB --> C[Done]\n")) orelse @panic("null");
    defer freeRows(testing.allocator, rows);
    const joined = try stripRows(testing.allocator, rows);
    defer testing.allocator.free(joined);
    try testing.expect(std.mem.indexOf(u8, joined, "Start ──▶ Ready?") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "Ready? ──▶ Done") != null);
}

test "flowchart: edge labels in both notations and all arrow styles" {
    const rows = (try render(testing.allocator,
        "flowchart TD\nA((Start)) -->|continue| B{Ready?}\nB -.->|no| C[Retry]\nB ==> D([Done])\n")) orelse @panic("null");
    defer freeRows(testing.allocator, rows);
    const joined = try stripRows(testing.allocator, rows);
    defer testing.allocator.free(joined);
    try testing.expect(std.mem.indexOf(u8, joined, "Start ──▶ (continue) Ready?") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "Ready? ╌╌▶ (no) Retry") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "Ready? ══▶ Done") != null);
}

test "flowchart: quoted labels and plain edges" {
    const rows = (try render(testing.allocator,
        "graph LR\nA[\"Start\"] --> B\n")) orelse @panic("null");
    defer freeRows(testing.allocator, rows);
    const joined = try stripRows(testing.allocator, rows);
    defer testing.allocator.free(joined);
    try testing.expect(std.mem.indexOf(u8, joined, "Start ──▶ B") != null);
}

test "flowchart: directives and amp chains are skipped, not fatal" {
    const rows = (try render(testing.allocator,
        "flowchart TD\nsubgraph s\nA-->B\nend\nclass A hot\nA & B --> C\nstyle A fill:#f9f\n")) orelse @panic("null");
    defer freeRows(testing.allocator, rows);
    const joined = try stripRows(testing.allocator, rows);
    defer testing.allocator.free(joined);
    try testing.expect(std.mem.indexOf(u8, joined, "A ──▶ B") != null);
    // `A & B --> C` is skipped entirely.
    try testing.expect(std.mem.indexOf(u8, joined, "C") == null);
}

test "sequence: messages render, participants and notes are skipped" {
    const rows = (try render(testing.allocator,
        "sequenceDiagram\nparticipant Alice\nAlice->>Bob: Hello\nBob-->>Alice: Hi\nNote over Alice: later\n")) orelse @panic("null");
    defer freeRows(testing.allocator, rows);
    const joined = try stripRows(testing.allocator, rows);
    defer testing.allocator.free(joined);
    try testing.expect(std.mem.indexOf(u8, joined, "Alice ──▶ Bob: Hello") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "Bob ──▶ Alice: Hi") != null);
    try testing.expect(std.mem.indexOf(u8, joined, "Note") == null);
}

test "unsupported diagrams return null (caller shows the source)" {
    try testing.expect((try render(testing.allocator, "pie\n  \"A\" : 50")) == null);
    try testing.expect((try render(testing.allocator, "gantt\n  title x")) == null);
    try testing.expect((try render(testing.allocator, "")) == null);
}

test "nodeId and nodeLabel extraction" {
    try testing.expectEqualStrings("A", nodeId("A[Start]"));
    try testing.expectEqualStrings("B", nodeId("B{Ready?}"));
    try testing.expectEqualStrings("A", nodeId("A((Start))"));
    try testing.expectEqualStrings("Start", nodeLabel("A[Start]"));
    try testing.expectEqualStrings("Ready?", nodeLabel("B{Ready?}"));
    try testing.expectEqualStrings("Start", nodeLabel("A((Start))"));
    try testing.expectEqualStrings("Done", nodeLabel("D([Done])"));
    try testing.expectEqualStrings("A", nodeLabel("A"));
    try testing.expectEqualStrings("A", nodeId("A;"));
}