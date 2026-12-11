//! Small vector drawings (icons) from a subset of SVG, drawn in one colour.
//!
//! Supported:
//! - `<svg viewBox>`, `<g>`, `<path d>` (every command, absolute and relative; arcs become
//!   Béziers), `<line>`, `<polyline>`, `<polygon>`, `<rect>` (`rx`, `ry`), `<circle>` and
//!   `<ellipse>`.
//! - `fill` and `stroke`: `none`, or any colour, which means the current colour (the one
//!   passed to `draw`), so one icon follows the control's state.
//! - `stroke-width`, `stroke-linecap`, `stroke-linejoin`, `opacity`, `fill-opacity` and
//!   `stroke-opacity`, as attributes or in `style="…"`, inherited from groups and from
//!   `<svg>`.
//! - `class`, and a `<style>` block of `.class { … }` rules, optionally inside
//!   `@media (max-width: 20px)` or `(min-width: …)` (joined with `and`). Width is the drawn
//!   size in physical pixels, so one file can drop detail at small sizes. A rule may set
//!   `display: none` (or `inline`), `stroke-width` and `opacity`.
//!
//! Everything else (transforms, gradients, text, `<defs>`, `<use>`, CSS selectors other than
//! classes) is skipped. Fills use the non-zero rule.

const std = @import("std");
const types = @import("types.zig");
const Path = @import("path.zig").Path;
const Point = types.Point;
const Rect = types.Rect;
const Color = types.Color;

pub const Error = error{ InvalidSvg, OutOfMemory };

pub const Vector = struct {
    arena: std.heap.ArenaAllocator,
    /// The viewBox.
    view: Rect,
    shapes: []const Shape,
    rules: []const Rule,

    pub const Shape = struct {
        /// In viewBox units.
        cmds: []const Path.Cmd,
        /// Opacity of the fill and of the stroke; null: none.
        fill: ?f32,
        stroke: ?f32,
        stroke_width: f32,
        cap: types.LineCap,
        join: types.LineJoin,
        opacity: f32,
        /// Space-separated classes of the element and its groups.
        classes: []const u8,
    };

    pub const Rule = struct {
        /// The drawn width in pixels must be within [min_px, max_px].
        min_px: f32 = 0,
        max_px: f32 = std.math.inf(f32),
        classes: []const []const u8,
        display: ?bool = null,
        stroke_width: ?f32 = null,
        opacity: ?f32 = null,
    };

    pub fn parse(gpa: std.mem.Allocator, svg: []const u8) Error!Vector {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        var p: Parser = .{ .a = arena.allocator(), .src = svg };
        try p.run();
        if (p.view == null) return error.InvalidSvg;
        return .{
            .arena = arena,
            .view = p.view.?,
            .shapes = p.shapes.items,
            .rules = p.rules.items,
        };
    }

    pub fn deinit(self: *Vector) void {
        self.arena.deinit();
    }

    /// The shape's look at `px` pixels wide, with the `<style>` rules applied; null: hidden.
    pub fn resolve(self: *const Vector, s: Shape, px: f32) ?Shape {
        var out = s;
        for (self.rules) |r| {
            if (px < r.min_px or px > r.max_px) continue;
            if (!hasAnyClass(s.classes, r.classes)) continue;
            if (r.display) |d| if (!d) return null;
            if (r.stroke_width) |w| out.stroke_width = w;
            if (r.opacity) |o| out.opacity = o;
        }
        return out;
    }

    /// Draws the picture fitted (aspect kept) and centred in `rect` (DIPs), in `color`.
    /// `scratch` is reused between calls.
    pub fn draw(self: *const Vector, canvas: anytype, scratch: *Path, rect: Rect, color: Color) void {
        if (self.view.w <= 0 or self.view.h <= 0) return;
        const s = @min(rect.w / self.view.w, rect.h / self.view.h);
        const scale = 1 / canvas.pixel();
        // Whole pixels for the origin, so strokes drawn on the half-pixel grid stay sharp.
        const ox = canvas.snap(rect.x + (rect.w - self.view.w * s) / 2);
        const oy = canvas.snap(rect.y + (rect.h - self.view.h * s) / 2);
        const px = self.view.w * s * scale;
        for (self.shapes) |shape0| {
            const shape = self.resolve(shape0, px) orelse continue;
            scratch.reset();
            for (shape.cmds) |c| {
                const ok = switch (c) {
                    .move => |q| scratch.moveTo(self.map(q, s, ox, oy)),
                    .line => |q| scratch.lineTo(self.map(q, s, ox, oy)),
                    .quad => |q| scratch.quadTo(self.map(q.c, s, ox, oy), self.map(q.p, s, ox, oy)),
                    .cubic => |q| scratch.cubicTo(self.map(q.c1, s, ox, oy), self.map(q.c2, s, ox, oy), self.map(q.p, s, ox, oy)),
                    .end => |e| if (e.closed) scratch.close() else scratch.cmds.append(scratch.gpa, .{ .end = .{ .closed = false } }),
                };
                ok catch return;
                if (c == .end) scratch.open = false;
            }
            if (shape.fill) |o| canvas.fillPath(scratch, color.withAlpha(color.a * o * shape.opacity));
            if (shape.stroke) |o| canvas.strokePath(scratch, color.withAlpha(color.a * o * shape.opacity), .{
                .width = shape.stroke_width * s,
                .cap = shape.cap,
                .join = shape.join,
            });
        }
    }

    fn map(self: *const Vector, p: Point, s: f32, ox: f32, oy: f32) Point {
        return .{ .x = ox + (p.x - self.view.x) * s, .y = oy + (p.y - self.view.y) * s };
    }
};

fn hasAnyClass(have: []const u8, want: []const []const u8) bool {
    var it = std.mem.tokenizeAny(u8, have, " \t\r\n");
    while (it.next()) |c| for (want) |w| if (std.mem.eql(u8, c, w)) return true;
    return false;
}

// ---------------------------------------------------------------- parsing

const Style = struct {
    fill: ?f32 = 1,
    stroke: ?f32 = null,
    fill_opacity: f32 = 1,
    stroke_opacity: f32 = 1,
    stroke_width: f32 = 1,
    cap: types.LineCap = .flat,
    join: types.LineJoin = .miter,
    opacity: f32 = 1,
    classes: []const u8 = "",
    hidden: bool = false,
};

const skipped_elements = [_][]const u8{
    "defs",           "title",          "desc",   "metadata", "symbol",        "clipPath", "mask", "pattern", "marker",
    "linearGradient", "radialGradient", "filter", "text",     "foreignObject", "script",
};

const Parser = struct {
    a: std.mem.Allocator,
    src: []const u8,
    i: usize = 0,
    view: ?Rect = null,
    shapes: std.ArrayList(Vector.Shape) = .empty,
    rules: std.ArrayList(Vector.Rule) = .empty,
    stack: std.ArrayList(Style) = .empty,
    /// Depth inside a skipped element (0: drawing).
    skip: usize = 0,
    seen_svg: bool = false,

    fn top(p: *Parser) Style {
        return if (p.stack.items.len > 0) p.stack.items[p.stack.items.len - 1] else .{};
    }

    fn run(p: *Parser) Error!void {
        while (p.i < p.src.len) {
            const lt = std.mem.indexOfScalarPos(u8, p.src, p.i, '<') orelse break;
            p.i = lt;
            if (std.mem.startsWith(u8, p.src[p.i..], "<!--")) {
                p.i = (std.mem.indexOfPos(u8, p.src, p.i, "-->") orelse return error.InvalidSvg) + 3;
            } else if (std.mem.startsWith(u8, p.src[p.i..], "<?") or std.mem.startsWith(u8, p.src[p.i..], "<!")) {
                p.i = (std.mem.indexOfScalarPos(u8, p.src, p.i, '>') orelse return error.InvalidSvg) + 1;
            } else if (std.mem.startsWith(u8, p.src[p.i..], "</")) {
                const end = std.mem.indexOfScalarPos(u8, p.src, p.i, '>') orelse return error.InvalidSvg;
                p.i = end + 1;
                if (p.skip > 0) {
                    p.skip -= 1;
                } else if (p.stack.items.len > 0) {
                    _ = p.stack.pop();
                }
            } else {
                try p.element();
            }
        }
        if (!p.seen_svg) return error.InvalidSvg;
    }

    fn element(p: *Parser) Error!void {
        p.i += 1;
        const name = p.ident();
        if (name.len == 0) return error.InvalidSvg;
        var attrs: std.ArrayList([2][]const u8) = .empty;
        var self_closing = false;
        while (true) {
            p.spaces();
            if (p.i >= p.src.len) return error.InvalidSvg;
            if (p.src[p.i] == '/') {
                self_closing = true;
                p.i += 1;
                continue;
            }
            if (p.src[p.i] == '>') {
                p.i += 1;
                break;
            }
            const an = p.ident();
            if (an.len == 0) return error.InvalidSvg;
            p.spaces();
            if (p.i >= p.src.len or p.src[p.i] != '=') return error.InvalidSvg;
            p.i += 1;
            p.spaces();
            if (p.i >= p.src.len) return error.InvalidSvg;
            const q = p.src[p.i];
            if (q != '"' and q != '\'') return error.InvalidSvg;
            const end = std.mem.indexOfScalarPos(u8, p.src, p.i + 1, q) orelse return error.InvalidSvg;
            try attrs.append(p.a, .{ an, p.src[p.i + 1 .. end] });
            p.i = end + 1;
        }

        if (p.skip > 0) {
            if (!self_closing) p.skip += 1;
            return;
        }
        for (skipped_elements) |s| {
            if (std.mem.eql(u8, name, s)) {
                if (!self_closing) p.skip = 1;
                return;
            }
        }

        if (std.mem.eql(u8, name, "style")) {
            if (self_closing) return;
            const end = std.mem.indexOfPos(u8, p.src, p.i, "</style") orelse return error.InvalidSvg;
            var css = p.src[p.i..end];
            if (std.mem.indexOf(u8, css, "<![CDATA[")) |c| {
                const ce = std.mem.lastIndexOf(u8, css, "]]>") orelse css.len;
                css = css[c + 9 .. ce];
            }
            try p.stylesheet(css);
            p.i = end;
            p.skip = 1; // the closing tag pops nothing
            return;
        }

        var st = p.top();
        st.classes = "";
        // Classes accumulate down the tree so a group's class applies to its shapes.
        var classes: []const u8 = p.top().classes;
        for (attrs.items) |kv| {
            if (std.mem.eql(u8, kv[0], "class")) {
                classes = if (classes.len == 0) kv[1] else try std.fmt.allocPrint(p.a, "{s} {s}", .{ classes, kv[1] });
            } else if (std.mem.eql(u8, kv[0], "style")) {
                var decls = std.mem.tokenizeScalar(u8, kv[1], ';');
                while (decls.next()) |d| {
                    const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
                    try applyProp(&st, trim(d[0..colon]), trim(d[colon + 1 ..]));
                }
            } else {
                try applyProp(&st, kv[0], kv[1]);
            }
        }
        st.classes = classes;

        if (std.mem.eql(u8, name, "svg")) {
            if (!p.seen_svg) {
                p.seen_svg = true;
                p.view = try viewBox(attrs.items);
            }
        } else if (std.mem.eql(u8, name, "g")) {
            // style only
        } else if (!st.hidden) {
            if (try p.shapeCmds(name, attrs.items)) |cmds| {
                try p.shapes.append(p.a, .{
                    .cmds = cmds,
                    .fill = if (st.fill) |f| f * st.fill_opacity else null,
                    .stroke = if (st.stroke) |s| s * st.stroke_opacity else null,
                    .stroke_width = st.stroke_width,
                    .cap = st.cap,
                    .join = st.join,
                    .opacity = st.opacity,
                    .classes = st.classes,
                });
            }
        }
        if (!self_closing) try p.stack.append(p.a, st);
    }

    fn shapeCmds(p: *Parser, name: []const u8, attrs: []const [2][]const u8) Error!?[]const Path.Cmd {
        var path = Path.init(p.a);
        const eql = std.mem.eql;
        if (eql(u8, name, "path")) {
            try pathData(&path, attr(attrs, "d") orelse return null);
        } else if (eql(u8, name, "line")) {
            try path.moveTo(.{ .x = num(attrs, "x1"), .y = num(attrs, "y1") });
            try path.lineTo(.{ .x = num(attrs, "x2"), .y = num(attrs, "y2") });
        } else if (eql(u8, name, "polyline") or eql(u8, name, "polygon")) {
            var nums: Numbers = .{ .s = attr(attrs, "points") orelse return null };
            var first = true;
            while (nums.more()) {
                const pt: Point = .{ .x = try nums.next(), .y = try nums.next() };
                if (first) try path.moveTo(pt) else try path.lineTo(pt);
                first = false;
            }
            if (eql(u8, name, "polygon")) try path.close();
        } else if (eql(u8, name, "rect")) {
            const r: Rect = .{ .x = num(attrs, "x"), .y = num(attrs, "y"), .w = num(attrs, "width"), .h = num(attrs, "height") };
            if (r.w <= 0 or r.h <= 0) return null;
            var rx = attrNum(attrs, "rx");
            var ry = attrNum(attrs, "ry");
            if (rx == null) rx = ry;
            if (ry == null) ry = rx;
            const ex = @min(rx orelse 0, r.w / 2);
            const ey = @min(ry orelse 0, r.h / 2);
            if (ex <= 0 or ey <= 0) {
                try path.addRect(r);
            } else {
                try roundRect(&path, r, ex, ey);
            }
        } else if (eql(u8, name, "circle")) {
            const rr = num(attrs, "r");
            if (rr <= 0) return null;
            try ellipse(&path, num(attrs, "cx"), num(attrs, "cy"), rr, rr);
        } else if (eql(u8, name, "ellipse")) {
            const rx = num(attrs, "rx");
            const ry = num(attrs, "ry");
            if (rx <= 0 or ry <= 0) return null;
            try ellipse(&path, num(attrs, "cx"), num(attrs, "cy"), rx, ry);
        } else return null;
        const cmds = try path.finish();
        return if (cmds.len == 0) null else cmds;
    }

    fn stylesheet(p: *Parser, css0: []const u8) Error!void {
        var css = try stripComments(p.a, css0);
        while (true) {
            css = trim(css);
            if (css.len == 0) return;
            if (std.mem.startsWith(u8, css, "@media")) {
                const open = std.mem.indexOfScalar(u8, css, '{') orelse return error.InvalidSvg;
                const close = matchingBrace(css, open) orelse return error.InvalidSvg;
                var range: [2]f32 = .{ 0, std.math.inf(f32) };
                if (!mediaRange(css[6..open], &range)) {
                    css = css[close + 1 ..];
                    continue; // a query we don't understand never matches
                }
                try p.ruleBlock(css[open + 1 .. close], range);
                css = css[close + 1 ..];
            } else if (css[0] == '@') {
                const semi = std.mem.indexOfAny(u8, css, ";{") orelse return;
                if (css[semi] == ';') {
                    css = css[semi + 1 ..];
                } else {
                    const close = matchingBrace(css, semi) orelse return error.InvalidSvg;
                    css = css[close + 1 ..];
                }
            } else {
                const close = std.mem.indexOfScalar(u8, css, '}') orelse return error.InvalidSvg;
                try p.ruleBlock(css[0 .. close + 1], .{ 0, std.math.inf(f32) });
                css = css[close + 1 ..];
            }
        }
    }

    /// `.a, .b { decls } .c { … }` under one media range.
    fn ruleBlock(p: *Parser, block: []const u8, range: [2]f32) Error!void {
        var rest = block;
        while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
            const close = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return error.InvalidSvg;
            var classes: std.ArrayList([]const u8) = .empty;
            var sels = std.mem.tokenizeScalar(u8, rest[0..open], ',');
            while (sels.next()) |sel0| {
                const sel = trim(sel0);
                // Only plain class selectors; others are ignored.
                if (sel.len > 1 and sel[0] == '.' and std.mem.indexOfAny(u8, sel[1..], " .:#[>+~") == null)
                    try classes.append(p.a, sel[1..]);
            }
            if (classes.items.len > 0) {
                var r: Vector.Rule = .{ .min_px = range[0], .max_px = range[1], .classes = classes.items };
                var decls = std.mem.tokenizeScalar(u8, rest[open + 1 .. close], ';');
                while (decls.next()) |d| {
                    const colon = std.mem.indexOfScalar(u8, d, ':') orelse continue;
                    const k = trim(d[0..colon]);
                    const v = trim(d[colon + 1 ..]);
                    if (std.mem.eql(u8, k, "display")) {
                        r.display = !std.mem.eql(u8, v, "none");
                    } else if (std.mem.eql(u8, k, "stroke-width")) {
                        r.stroke_width = parseLength(v);
                    } else if (std.mem.eql(u8, k, "opacity")) {
                        r.opacity = parseLength(v);
                    }
                }
                try p.rules.append(p.a, r);
            }
            rest = rest[close + 1 ..];
        }
    }

    fn ident(p: *Parser) []const u8 {
        const start = p.i;
        while (p.i < p.src.len) : (p.i += 1) {
            const ch = p.src[p.i];
            if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == ':' or ch == '.')) break;
        }
        return p.src[start..p.i];
    }

    fn spaces(p: *Parser) void {
        while (p.i < p.src.len and std.ascii.isWhitespace(p.src[p.i])) p.i += 1;
    }
};

fn applyProp(st: *Style, k: []const u8, v: []const u8) Error!void {
    const eql = std.mem.eql;
    if (eql(u8, k, "fill")) {
        st.fill = if (eql(u8, v, "none") or eql(u8, v, "transparent")) null else 1;
    } else if (eql(u8, k, "stroke")) {
        st.stroke = if (eql(u8, v, "none") or eql(u8, v, "transparent")) null else 1;
    } else if (eql(u8, k, "fill-opacity")) {
        st.fill_opacity = parseLength(v) orelse 1;
    } else if (eql(u8, k, "stroke-opacity")) {
        st.stroke_opacity = parseLength(v) orelse 1;
    } else if (eql(u8, k, "opacity")) {
        st.opacity *= parseLength(v) orelse 1;
    } else if (eql(u8, k, "stroke-width")) {
        st.stroke_width = parseLength(v) orelse st.stroke_width;
    } else if (eql(u8, k, "stroke-linecap")) {
        st.cap = if (eql(u8, v, "round")) .round else if (eql(u8, v, "square")) .square else .flat;
    } else if (eql(u8, k, "stroke-linejoin")) {
        st.join = if (eql(u8, v, "round")) .round else if (eql(u8, v, "bevel")) .bevel else .miter;
    } else if (eql(u8, k, "display")) {
        if (eql(u8, v, "none")) st.hidden = true;
    } else if (eql(u8, k, "visibility")) {
        st.hidden = eql(u8, v, "hidden") or eql(u8, v, "collapse");
    }
}

fn viewBox(attrs: []const [2][]const u8) Error!Rect {
    if (attr(attrs, "viewBox")) |vb| {
        var n: Numbers = .{ .s = vb };
        const r: Rect = .{ .x = try n.next(), .y = try n.next(), .w = try n.next(), .h = try n.next() };
        if (r.w <= 0 or r.h <= 0) return error.InvalidSvg;
        return r;
    }
    const w = attrNum(attrs, "width") orelse return error.InvalidSvg;
    const h = attrNum(attrs, "height") orelse return error.InvalidSvg;
    if (w <= 0 or h <= 0) return error.InvalidSvg;
    return .{ .w = w, .h = h };
}

/// `(max-width: 20px) and (min-width: 10px)`, optionally after `screen and`/`all and`.
fn mediaRange(q0: []const u8, range: *[2]f32) bool {
    var q = trim(q0);
    if (q.len == 0) return true;
    var it = std.mem.splitSequence(u8, q, " and ");
    while (it.next()) |part0| {
        q = trim(part0);
        if (std.mem.eql(u8, q, "all") or std.mem.eql(u8, q, "screen")) continue;
        if (q.len < 2 or q[0] != '(' or q[q.len - 1] != ')') return false;
        const inner = q[1 .. q.len - 1];
        const colon = std.mem.indexOfScalar(u8, inner, ':') orelse return false;
        const k = trim(inner[0..colon]);
        const v = parseLength(trim(inner[colon + 1 ..])) orelse return false;
        if (std.mem.eql(u8, k, "max-width")) {
            range[1] = @min(range[1], v);
        } else if (std.mem.eql(u8, k, "min-width")) {
            range[0] = @max(range[0], v);
        } else return false;
    }
    return true;
}

fn matchingBrace(s: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < s.len) : (i += 1) {
        if (s[i] == '{') depth += 1;
        if (s[i] == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn stripComments(a: std.mem.Allocator, css: []const u8) Error![]const u8 {
    if (std.mem.indexOf(u8, css, "/*") == null) return css;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, css, i, "/*")) |s| {
        try out.appendSlice(a, css[i..s]);
        i = (std.mem.indexOfPos(u8, css, s + 2, "*/") orelse css.len - 2) + 2;
    }
    try out.appendSlice(a, css[@min(i, css.len)..]);
    return out.items;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn attr(attrs: []const [2][]const u8, name: []const u8) ?[]const u8 {
    for (attrs) |kv| if (std.mem.eql(u8, kv[0], name)) return kv[1];
    return null;
}

fn attrNum(attrs: []const [2][]const u8, name: []const u8) ?f32 {
    return parseLength(attr(attrs, name) orelse return null);
}

fn num(attrs: []const [2][]const u8, name: []const u8) f32 {
    return attrNum(attrs, name) orelse 0;
}

/// A number with an optional `px` unit.
fn parseLength(s0: []const u8) ?f32 {
    var s = trim(s0);
    if (std.mem.endsWith(u8, s, "px")) s = s[0 .. s.len - 2];
    return std.fmt.parseFloat(f32, s) catch null;
}

/// Numbers in path data and point lists: separated by spaces and commas, or not at all
/// ("1-2.5.5" is 1, -2.5, 0.5).
const Numbers = struct {
    s: []const u8,
    i: usize = 0,

    fn skipSep(n: *Numbers) void {
        while (n.i < n.s.len and (std.ascii.isWhitespace(n.s[n.i]) or n.s[n.i] == ',')) n.i += 1;
    }

    fn more(n: *Numbers) bool {
        n.skipSep();
        return n.i < n.s.len and (std.ascii.isDigit(n.s[n.i]) or n.s[n.i] == '-' or n.s[n.i] == '+' or n.s[n.i] == '.');
    }

    fn next(n: *Numbers) Error!f32 {
        n.skipSep();
        const start = n.i;
        if (n.i < n.s.len and (n.s[n.i] == '-' or n.s[n.i] == '+')) n.i += 1;
        var dot = false;
        var digits = false;
        while (n.i < n.s.len) : (n.i += 1) {
            const ch = n.s[n.i];
            if (std.ascii.isDigit(ch)) {
                digits = true;
            } else if (ch == '.' and !dot) {
                dot = true;
            } else break;
        }
        if (!digits) return error.InvalidSvg;
        if (n.i < n.s.len and (n.s[n.i] == 'e' or n.s[n.i] == 'E')) {
            var j = n.i + 1;
            if (j < n.s.len and (n.s[j] == '-' or n.s[j] == '+')) j += 1;
            if (j < n.s.len and std.ascii.isDigit(n.s[j])) {
                n.i = j;
                while (n.i < n.s.len and std.ascii.isDigit(n.s[n.i])) n.i += 1;
            }
        }
        return std.fmt.parseFloat(f32, n.s[start..n.i]) catch error.InvalidSvg;
    }

    /// An arc flag: one digit, 0 or 1, which may run into the next number.
    fn flag(n: *Numbers) Error!bool {
        n.skipSep();
        if (n.i >= n.s.len) return error.InvalidSvg;
        const ch = n.s[n.i];
        if (ch != '0' and ch != '1') return error.InvalidSvg;
        n.i += 1;
        return ch == '1';
    }
};

pub fn pathData(path: *Path, d: []const u8) Error!void {
    var n: Numbers = .{ .s = d };
    var cur: Point = .{};
    var start: Point = .{};
    // The last control point, for S and T.
    var last_c: ?Point = null;
    var last_q: ?Point = null;
    var cmd: u8 = 0;
    while (true) {
        n.skipSep();
        if (n.i >= n.s.len) break;
        const ch = n.s[n.i];
        if (std.ascii.isAlphabetic(ch)) {
            cmd = ch;
            n.i += 1;
            if (cmd == 'z' or cmd == 'Z') {
                try path.close();
                cur = start;
                last_c = null;
                last_q = null;
                continue;
            }
        } else if (cmd == 0) {
            return error.InvalidSvg;
        }
        const rel = std.ascii.isLower(cmd);
        const base: Point = if (rel) cur else .{};
        var keep_c = false;
        var keep_q = false;
        switch (std.ascii.toUpper(cmd)) {
            'M' => {
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.moveTo(p);
                cur = p;
                start = p;
                // Further pairs are lines.
                cmd = if (rel) 'l' else 'L';
            },
            'L' => {
                cur = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.lineTo(cur);
            },
            'H' => {
                const x = try n.next();
                cur.x = if (rel) cur.x + x else x;
                try path.lineTo(cur);
            },
            'V' => {
                const y = try n.next();
                cur.y = if (rel) cur.y + y else y;
                try path.lineTo(cur);
            },
            'C' => {
                const c1 = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                const c2 = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.cubicTo(c1, c2, p);
                last_c = c2;
                keep_c = true;
                cur = p;
            },
            'S' => {
                const c1 = if (last_c) |c| cur.add(cur.sub(c)) else cur;
                const c2 = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.cubicTo(c1, c2, p);
                last_c = c2;
                keep_c = true;
                cur = p;
            },
            'Q' => {
                const c = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.quadTo(c, p);
                last_q = c;
                keep_q = true;
                cur = p;
            },
            'T' => {
                const c = if (last_q) |q| cur.add(cur.sub(q)) else cur;
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try path.quadTo(c, p);
                last_q = c;
                keep_q = true;
                cur = p;
            },
            'A' => {
                const rx = try n.next();
                const ry = try n.next();
                const rot = try n.next();
                const large = try n.flag();
                const sweep = try n.flag();
                const p = (Point{ .x = try n.next(), .y = try n.next() }).add(base);
                try arc(path, cur, p, rx, ry, rot, large, sweep);
                cur = p;
            },
            else => return error.InvalidSvg,
        }
        if (!keep_c) last_c = null;
        if (!keep_q) last_q = null;
    }
}

/// An SVG elliptical arc from `p0` to `p1`, as cubic Béziers (SVG implementation notes,
/// appendix B.2.4).
fn arc(path: *Path, p0: Point, p1: Point, rx0: f32, ry0: f32, rot_deg: f32, large: bool, sweep: bool) Error!void {
    if (p0.x == p1.x and p0.y == p1.y) return;
    var rx = @abs(rx0);
    var ry = @abs(ry0);
    if (rx == 0 or ry == 0) return path.lineTo(p1);
    const phi = rot_deg * std.math.pi / 180;
    const cos_p = @cos(phi);
    const sin_p = @sin(phi);
    const dx = (p0.x - p1.x) / 2;
    const dy = (p0.y - p1.y) / 2;
    const x1 = cos_p * dx + sin_p * dy;
    const y1 = -sin_p * dx + cos_p * dy;
    const lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
    if (lambda > 1) {
        const s = @sqrt(lambda);
        rx *= s;
        ry *= s;
    }
    const num_ = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
    const den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
    var coef = if (den == 0) 0 else @sqrt(@max(0, num_ / den));
    if (large == sweep) coef = -coef;
    const cxp = coef * rx * y1 / ry;
    const cyp = -coef * ry * x1 / rx;
    const cx = cos_p * cxp - sin_p * cyp + (p0.x + p1.x) / 2;
    const cy = sin_p * cxp + cos_p * cyp + (p0.y + p1.y) / 2;
    const ang = struct {
        fn f(ux: f32, uy: f32, vx: f32, vy: f32) f32 {
            return std.math.atan2(ux * vy - uy * vx, ux * vx + uy * vy);
        }
    }.f;
    const t1 = ang(1, 0, (x1 - cxp) / rx, (y1 - cyp) / ry);
    var dt = ang((x1 - cxp) / rx, (y1 - cyp) / ry, (-x1 - cxp) / rx, (-y1 - cyp) / ry);
    if (!sweep and dt > 0) dt -= 2 * std.math.pi;
    if (sweep and dt < 0) dt += 2 * std.math.pi;
    const segs: usize = @intFromFloat(@max(1, @ceil(@abs(dt) / (std.math.pi / 2.0) - 0.001)));
    const step = dt / @as(f32, @floatFromInt(segs));
    const k = 4.0 / 3.0 * @tan(step / 4);
    var t = t1;
    for (0..segs) |si| {
        const c0 = @cos(t);
        const s0 = @sin(t);
        const c1 = @cos(t + step);
        const s1 = @sin(t + step);
        const pt = struct {
            fn f(ccx: f32, ccy: f32, rrx: f32, rry: f32, cp: f32, sp: f32, x: f32, y: f32) Point {
                return .{ .x = ccx + rrx * x * cp - rry * y * sp, .y = ccy + rrx * x * sp + rry * y * cp };
            }
        }.f;
        const a1 = pt(cx, cy, rx, ry, cos_p, sin_p, c0 - k * s0, s0 + k * c0);
        const a2 = pt(cx, cy, rx, ry, cos_p, sin_p, c1 + k * s1, s1 - k * c1);
        const end = if (si == segs - 1) p1 else pt(cx, cy, rx, ry, cos_p, sin_p, c1, s1);
        try path.cubicTo(a1, a2, end);
        t += step;
    }
}

const kappa: f32 = 0.5522847498;

fn ellipse(path: *Path, cx: f32, cy: f32, rx: f32, ry: f32) Error!void {
    const kx = rx * kappa;
    const ky = ry * kappa;
    try path.moveTo(.{ .x = cx + rx, .y = cy });
    try path.cubicTo(.{ .x = cx + rx, .y = cy + ky }, .{ .x = cx + kx, .y = cy + ry }, .{ .x = cx, .y = cy + ry });
    try path.cubicTo(.{ .x = cx - kx, .y = cy + ry }, .{ .x = cx - rx, .y = cy + ky }, .{ .x = cx - rx, .y = cy });
    try path.cubicTo(.{ .x = cx - rx, .y = cy - ky }, .{ .x = cx - kx, .y = cy - ry }, .{ .x = cx, .y = cy - ry });
    try path.cubicTo(.{ .x = cx + kx, .y = cy - ry }, .{ .x = cx + rx, .y = cy - ky }, .{ .x = cx + rx, .y = cy });
    try path.close();
}

fn roundRect(path: *Path, r: Rect, ex: f32, ey: f32) Error!void {
    const kx = ex * kappa;
    const ky = ey * kappa;
    const x0 = r.x;
    const y0 = r.y;
    const x1 = r.right();
    const y1 = r.bottom();
    try path.moveTo(.{ .x = x0 + ex, .y = y0 });
    try path.lineTo(.{ .x = x1 - ex, .y = y0 });
    try path.cubicTo(.{ .x = x1 - ex + kx, .y = y0 }, .{ .x = x1, .y = y0 + ey - ky }, .{ .x = x1, .y = y0 + ey });
    try path.lineTo(.{ .x = x1, .y = y1 - ey });
    try path.cubicTo(.{ .x = x1, .y = y1 - ey + ky }, .{ .x = x1 - ex + kx, .y = y1 }, .{ .x = x1 - ex, .y = y1 });
    try path.lineTo(.{ .x = x0 + ex, .y = y1 });
    try path.cubicTo(.{ .x = x0 + ex - kx, .y = y1 }, .{ .x = x0, .y = y1 - ey + ky }, .{ .x = x0, .y = y1 - ey });
    try path.lineTo(.{ .x = x0, .y = y0 + ey });
    try path.cubicTo(.{ .x = x0, .y = y0 + ey - ky }, .{ .x = x0 + ex - kx, .y = y0 }, .{ .x = x0 + ex, .y = y0 });
    try path.close();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn countKind(cmds: []const Path.Cmd, kind: std.meta.Tag(Path.Cmd)) usize {
    var n: usize = 0;
    for (cmds) |c| {
        if (c == kind) n += 1;
    }
    return n;
}

test "path data: every command, absolute and relative, compact numbers" {
    var path = Path.init(testing.allocator);
    defer path.deinit();
    try pathData(&path, "M1 1h4v4H1zm8 0l2-2.5.5 1L13,1 C13 2 14 3 15 3s2 1 2 2Q18 6 19 6t2 0 A2 2 0 0 1 25 6a1 1 0 1 1-2 0z");
    const cmds = try path.finish();
    try testing.expectEqual(@as(usize, 2), countKind(cmds, .move));
    try testing.expectEqual(@as(usize, 2), countKind(cmds, .end));
    // m after z starts from the closed figure's start (1,1) → (9,1).
    var moves: [2]Point = undefined;
    var mi: usize = 0;
    for (cmds) |c| {
        if (c != .move) continue;
        if (mi < 2) moves[mi] = c.move;
        mi += 1;
    }
    try testing.expectEqual(Point{ .x = 9, .y = 1 }, moves[1]);
    try testing.expectEqual(@as(usize, 2), countKind(cmds, .quad));
    // C + S, then arcs: a half circle is two quarter cubics, each arc here ≥ 2 segments.
    try testing.expect(countKind(cmds, .cubic) >= 2 + 2 + 2);
    // The last arc ends exactly where asked: (25-2, 6).
    var last: Point = .{};
    for (cmds) |c| switch (c) {
        .cubic => |q| last = q.p,
        else => {},
    };
    try testing.expectApproxEqAbs(@as(f32, 23), last.x, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6), last.y, 1e-4);
}

test "bad path data is an error" {
    var path = Path.init(testing.allocator);
    defer path.deinit();
    try testing.expectError(error.InvalidSvg, pathData(&path, "1 2 3"));
    try testing.expectError(error.InvalidSvg, pathData(&path, "M1 2 L"));
    try testing.expectError(error.InvalidSvg, pathData(&path, "M0 0 A1 1 0 2 1 3 3"));
}

test "shapes, inherited paint, opacity and classes" {
    var v = try Vector.parse(testing.allocator,
        \\<?xml version="1.0"?>
        \\<!-- an icon -->
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-linecap="round">
        \\  <title>Test</title>
        \\  <defs><linearGradient id="g"><stop offset="0"/></linearGradient></defs>
        \\  <g class="detail" stroke-width="1.5">
        \\    <rect x="1" y="1" width="6" height="6" rx="1"/>
        \\    <circle cx="12" cy="4" r="3" fill="#000" fill-opacity=".4"/>
        \\  </g>
        \\  <line x1="1" y1="10" x2="15" y2="10" class="base" style="stroke-width: 2; opacity: .5"/>
        \\  <polygon points="1,12 4,15 1,15"/>
        \\  <ellipse cx="10" cy="13" rx="3" ry="2" display="none"/>
        \\</svg>
    );
    defer v.deinit();
    try testing.expectEqual(Rect{ .w = 16, .h = 16 }, v.view);
    try testing.expectEqual(@as(usize, 4), v.shapes.len);
    const rect = v.shapes[0];
    try testing.expectEqual(@as(?f32, null), rect.fill);
    try testing.expectEqual(@as(?f32, 1), rect.stroke);
    try testing.expectEqual(@as(f32, 1.5), rect.stroke_width);
    try testing.expectEqual(types.LineCap.round, rect.cap);
    try testing.expectEqualStrings("detail", rect.classes);
    try testing.expectApproxEqAbs(@as(f32, 0.4), v.shapes[1].fill.?, 1e-6);
    const line = v.shapes[2];
    try testing.expectEqual(@as(f32, 2), line.stroke_width);
    try testing.expectEqual(@as(f32, 0.5), line.opacity);
    try testing.expectEqualStrings("base", line.classes);
    try testing.expectEqual(@as(usize, 1), countKind(v.shapes[3].cmds, .end));
}

test "@media rules hide detail and thin strokes at small sizes" {
    var v = try Vector.parse(testing.allocator,
        \\<svg viewBox="0 0 32 32" stroke="currentColor" fill="none">
        \\<style>
        \\  .main { stroke-width: 2 }
        \\  /* small sizes: no detail, heavier lines */
        \\  @media (max-width: 20px) { .detail { display: none } .main { stroke-width: 3 } }
        \\  @media screen and (min-width: 48px) { .big { opacity: .5 } }
        \\  @media (prefers-reduced-motion: reduce) { .main { display: none } }
        \\</style>
        \\<path class="main big" d="M2 2H30"/>
        \\<g class="detail"><path d="M2 10H30"/></g>
        \\</svg>
    );
    defer v.deinit();
    try testing.expectEqual(@as(usize, 2), v.shapes.len);
    const main = v.shapes[0];
    const detail = v.shapes[1];
    // 16 px: the detail goes and the line gets heavier; 32 px: as drawn. The unknown
    // media feature never matches, so .main stays visible.
    try testing.expect(v.resolve(detail, 16) == null);
    try testing.expectEqual(@as(f32, 3), v.resolve(main, 16).?.stroke_width);
    try testing.expect(v.resolve(detail, 32) != null);
    try testing.expectEqual(@as(f32, 2), v.resolve(main, 32).?.stroke_width);
    try testing.expectEqual(@as(f32, 1), v.resolve(main, 32).?.opacity);
    try testing.expectEqual(@as(f32, 0.5), v.resolve(main, 64).?.opacity);
}

test "not an SVG" {
    try testing.expectError(error.InvalidSvg, Vector.parse(testing.allocator, "hello"));
    try testing.expectError(error.InvalidSvg, Vector.parse(testing.allocator, "<svg><path d='M0 0'/></svg>"));
    try testing.expectError(error.InvalidSvg, Vector.parse(testing.allocator, "<svg viewBox='0 0 16 16'><path d='M0 0 L"));
    try testing.expectError(error.InvalidSvg, Vector.parse(testing.allocator, "<svg viewBox='0 0 16 16'><path d='Q'/></svg>"));
}
