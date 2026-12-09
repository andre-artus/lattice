//! A window's widget tree and its interaction state: layout passes, painting, hit-testing,
//! hover, pointer capture, keyboard focus, Tab navigation, access keys and the theme.

const std = @import("std");
const gfx = @import("../gfx/root.zig");
const platform = @import("../platform/root.zig");
const Widget = @import("widget.zig").Widget;
const ev = @import("event.zig");
const Theme = @import("theme.zig").Theme;
const Callback = @import("callback.zig").Callback;
const TipBody = @import("tooltip.zig").TipBody;
const a11y = @import("a11y.zig");
const a11y_tree = @import("a11y_tree.zig");

const Point = gfx.Point;
const Rect = gfx.Rect;
const Event = ev.Event;

pub const ThemeMode = enum { system, light, dark };

pub const Ui = struct {
    gpa: std.mem.Allocator,
    platform: *platform.Platform,
    window: ?*platform.Window = null,
    root: ?*Widget = null,
    theme: Theme = Theme.light,
    theme_mode: ThemeMode = .system,

    /// The deepest widget under the pointer (its ancestors are hovered too).
    hovered: ?*Widget = null,
    captured: ?*Widget = null,
    buttons: platform.Buttons = .{},
    focused: ?*Widget = null,
    /// Focus came from the keyboard: show focus rings.
    focus_visible: bool = false,
    window_focused: bool = true,
    /// Alt is held: underline access keys.
    show_access_keys: bool = false,
    needs_layout: bool = true,
    /// Bumped whenever widgets leave the tree, so event routing can stop safely.
    tree_version: u64 = 0,

    /// Timers widgets started, so they can be stopped when the widget leaves.
    timers: std.ArrayList(Timer) = .empty,
    next_timer: usize = 1,
    /// An open popup (drop-down, menu) closes when the user clicks or scrolls outside
    /// `owner`, the window loses focus, moves or resizes.
    dismiss: ?Dismiss = null,
    /// Popup windows copy their owner's theme.
    follow: ?*Ui = null,
    /// Gets every key press and typed character instead of the focused widget: an open menu.
    key_grab: ?KeyGrab = null,
    /// Callbacks to run once the current event is over (`post`).
    posted: std.ArrayList(Callback(*Ui)) = .empty,
    /// Alt went down and nothing else happened since: releasing it opens the menu bar.
    alt_alone: bool = false,

    // Tooltips: `tip_owner` is the widget under the pointer that has a tooltip; its tip
    // shows after a rest, in a click-through popup window.
    tip: ?*Ui = null,
    tip_owner: ?*Widget = null,
    tip_pos: Point = .{},
    tip_waiting: bool = false,
    tip_shown: bool = false,

    /// The user asked to close the window; set the bool to keep it open.
    on_close_requested: Callback(*bool) = .none,
    /// The window is gone (the widget tree with it).
    on_closed: Callback(*Ui) = .none,
    /// Files were dropped on the window (needs `.window = .{ .accept_files = true }`). The
    /// paths are valid only during the call; `hitTest(drop.pos)` says what they landed on.
    on_files_dropped: Callback(platform.FileDrop) = .none,
    /// The theme switched between light and dark (Windows changed, or `setThemeMode`).
    /// `ui.theme` is already the new one. For what the app styles itself (a viewer's own
    /// colours, thumbnails); widgets repaint on their own.
    on_theme_changed: Callback(*Ui) = .none,
    /// A key or mouse button press that no widget, menu shortcut, access key or Tab
    /// navigation used: the app's own bindings (next/previous with the arrow keys while a
    /// viewer has focus, the mouse's back and forward buttons). `UnhandledInput.within`
    /// tells where focus or the pointer was. A key a text box types still arrives here as
    /// a key press (its character went to the box), so check `within` before acting on
    /// plain letters.
    on_unhandled_input: Callback(UnhandledInput) = .none,
    /// Widgets that assistive technology has asked about, by accessibility id.
    a11y_ids: std.AutoHashMapUnmanaged(u32, *Widget) = .empty,
    next_a11y_id: u32 = 0,
    /// Parsed icons by the address of their SVG text (null: it didn't parse).
    vectors: std.AutoHashMapUnmanaged(usize, ?*gfx.Vector) = .empty,
    /// Reused while drawing icons.
    vector_path: ?gfx.Path = null,

    const max_depth = 128;
    const tip_timer: usize = std.math.maxInt(usize);
    const tip_hide_timer: usize = std.math.maxInt(usize) - 1;
    const post_timer: usize = std.math.maxInt(usize) - 2;
    pub const tip_delay_ms = 500;
    pub const tip_duration_ms = 10_000;

    pub const Timer = struct { id: usize, widget: *Widget };
    pub const Dismiss = struct {
        owner: *Widget,
        callback: Callback(*Widget),
        /// Any press dismisses, even on `owner` (context menus).
        anywhere: bool = false,
    };
    pub const KeyGrab = struct { owner: *Widget, handler: Callback(Event) };

    /// Input that went unused (`on_unhandled_input`).
    pub const UnhandledInput = struct {
        input: union(enum) {
            key_down: platform.KeyEvent,
            pointer_down: platform.ButtonEvent,
        },
        /// Where it went: the focused widget (keys) or the one under the pointer (buttons).
        /// Null when there was none. Valid only during the call.
        target: ?*Widget,

        /// The input went to `w` or something inside it.
        pub fn within(self: UnhandledInput, w: *const Widget) bool {
            const t = self.target orelse return false;
            return w.isAncestorOrSelf(t);
        }
    };

    pub const Options = struct {
        window: platform.Window.Options = .{},
        theme_mode: ThemeMode = .system,
    };

    pub fn create(gpa: std.mem.Allocator, p: *platform.Platform, opts: Options) !*Ui {
        const self = try gpa.create(Ui);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .platform = p, .theme_mode = opts.theme_mode };
        self.syncTheme();
        self.window = try platform.Window.create(p, opts.window, .of(Ui, self, onPlatformEvent));
        self.window.?.setImeEnabled(false);
        self.window.?.setAccessible(a11y_tree.tree(self));
        self.syncTheme();
        return self;
    }

    /// Closes the window (if still open), frees the widget tree and the Ui.
    pub fn destroy(self: *Ui) void {
        if (self.tip) |t| t.destroy();
        if (self.window) |w| {
            w.setAccessible(null);
            w.destroy();
        }
        if (self.root) |r| r.destroy();
        self.a11y_ids.deinit(self.gpa);
        var vi = self.vectors.valueIterator();
        while (vi.next()) |v| if (v.*) |vec| {
            vec.deinit();
            self.gpa.destroy(vec);
        };
        self.vectors.deinit(self.gpa);
        if (self.vector_path) |*vp| vp.deinit();
        self.timers.deinit(self.gpa);
        self.posted.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Replaces the root widget (the old one is destroyed).
    pub fn setRoot(self: *Ui, root: *Widget) void {
        if (self.root) |old| old.destroy();
        std.debug.assert(root.parent == null);
        self.root = root;
        root.setUi(self);
        self.invalidateLayout();
    }

    pub fn show(self: *Ui) void {
        if (self.window) |w| w.show();
    }

    /// `svg` parsed (see `gfx.Vector`), once per Ui; null if it isn't a usable SVG. Keyed
    /// by the text's address, so `svg` must outlive the Ui (embedded or static text).
    pub fn vector(self: *Ui, svg: []const u8) ?*const gfx.Vector {
        const gop = self.vectors.getOrPut(self.gpa, @intFromPtr(svg.ptr)) catch return null;
        if (gop.found_existing) return gop.value_ptr.*;
        gop.value_ptr.* = null;
        const v = self.gpa.create(gfx.Vector) catch return null;
        v.* = gfx.Vector.parse(self.gpa, svg) catch |e| {
            self.gpa.destroy(v);
            std.log.scoped(.lattice).warn("icon SVG not drawn: {t}", .{e});
            return null;
        };
        gop.value_ptr.* = v;
        return v;
    }

    /// Draws `svg` (see `vector`) fitted and centred in `rect`, in `color`.
    pub fn drawVector(self: *Ui, c: *gfx.Canvas, svg: []const u8, rect: Rect, color: gfx.Color) void {
        const v = self.vector(svg) orelse return;
        if (self.vector_path == null) self.vector_path = gfx.Path.init(self.gpa);
        v.draw(c, &self.vector_path.?, rect, color);
    }

    pub fn textSystem(self: *Ui) *gfx.TextSystem {
        return &self.platform.text;
    }

    /// Rounds a DIP length to whole device pixels. Scroll offsets go through this, so
    /// scrolled lines and text stay on the pixel grid at fractional scales (125%, 175%).
    pub fn snap(self: *const Ui, v: f32) f32 {
        const w = self.window orelse return v;
        const s = w.scale();
        return if (s > 0) @round(v * s) / s else v;
    }

    /// `snap` for f64 offsets (DataGrid rows).
    pub fn snap64(self: *const Ui, v: f64) f64 {
        const w = self.window orelse return v;
        const s: f64 = w.scale();
        return if (s > 0) @round(v * s) / s else v;
    }

    pub fn invalidate(self: *Ui) void {
        if (self.window) |w| w.invalidate();
    }

    pub fn invalidateLayout(self: *Ui) void {
        self.needs_layout = true;
        self.invalidate();
    }

    pub fn setThemeMode(self: *Ui, mode: ThemeMode) void {
        self.theme_mode = mode;
        self.syncTheme();
        self.invalidateLayout();
    }

    fn syncTheme(self: *Ui) void {
        const dark = switch (self.theme_mode) {
            .system => if (self.window) |w| w.isDark() else self.platform.isDarkMode(),
            .light => false,
            .dark => true,
        };
        const changed = dark != self.theme.is_dark;
        self.theme = if (dark) Theme.dark else Theme.light;
        if (changed) self.on_theme_changed.call(self);
    }

    // ------------------------------------------------------------ layout and paint

    pub fn layoutIfNeeded(self: *Ui) void {
        if (!self.needs_layout) return;
        self.needs_layout = false;
        const root = self.root orelse return;
        const w = self.window orelse return;
        const size = w.clientSize();
        _ = root.measure(self, size);
        root.arrange(self, Rect.fromSize(size));
    }

    fn paint(self: *Ui, c: *gfx.Canvas) void {
        if (self.follow) |o| self.theme = o.theme;
        self.layoutIfNeeded();
        c.clear(self.theme.window_bg);
        var ctx: ev.PaintContext = .{ .canvas = c, .ui = self, .theme = &self.theme };
        if (self.root) |r| paintTree(r, &ctx);
        if (self.follow != null) self.paintPopupShadow(c);
    }

    /// Popups draw their own shade instead of using CS_DROPSHADOW: the system shadow is a
    /// separate SysShadow window per popup, which automation tools can mistake for the app
    /// window and which has been abused by kernel exploits. Two bands just inside the
    /// border, stronger at the edge.
    fn paintPopupShadow(self: *Ui, c: *gfx.Canvas) void {
        const w = self.window orelse return;
        const s = w.clientSize();
        if (s.w < 8 or s.h < 8) return;
        const shade = self.theme.popup_shadow;
        const soft = shade.withAlpha(shade.a / 2);
        // Right edge, then bottom edge (the border is the outermost DIP).
        c.fillRect(.{ .x = s.w - 3, .y = 2, .w = 2, .h = s.h - 3 }, shade);
        c.fillRect(.{ .x = s.w - 4, .y = 3, .w = 1, .h = s.h - 5 }, soft);
        c.fillRect(.{ .x = 2, .y = s.h - 3, .w = s.w - 5, .h = 2 }, shade);
        c.fillRect(.{ .x = 3, .y = s.h - 4, .w = s.w - 7, .h = 1 }, soft);
    }

    fn paintTree(w: *Widget, ctx: *ev.PaintContext) void {
        if (!w.flags.visible) return;
        const c = ctx.canvas;
        c.save();
        defer c.restore();
        c.translate(w.bounds.x, w.bounds.y);
        if (w.flags.clip) c.pushClip(w.localBounds());
        defer if (w.flags.clip) c.popClip();
        w.vtable.paint(w, ctx);
        for (w.children.items) |child| paintTree(child, ctx);
    }

    // ------------------------------------------------------------ hit testing

    /// The deepest hit-testable widget at window position `p`.
    pub fn hitTest(self: *Ui, p: Point) ?*Widget {
        self.layoutIfNeeded();
        const root = self.root orelse return null;
        return hitTestIn(root, p);
    }

    /// Whether window point `p` is inside `w` (and every clipping ancestor), using current bounds.
    fn widgetContains(w: *const Widget, p: Point) bool {
        if (!w.flags.visible or !w.absoluteBounds().contains(p)) return false;
        var cur = w.parent;
        while (cur) |c| : (cur = c.parent) {
            if (!c.flags.visible) return false;
            if (c.flags.clip and !c.absoluteBounds().contains(p)) return false;
        }
        return true;
    }

    fn hitTestIn(w: *Widget, p: Point) ?*Widget {
        if (!w.flags.visible or !w.bounds.contains(p)) return null;
        const local = p.sub(w.bounds.origin());
        var i = w.children.items.len;
        while (i > 0) {
            i -= 1;
            if (hitTestIn(w.children.items[i], local)) |h| return h;
        }
        return if (w.flags.hit_test) w else null;
    }

    /// `w`, or the nearest ancestor that isn't inside a disabled subtree.
    fn interactive(w: ?*Widget) ?*Widget {
        var target = w;
        var cur = w;
        while (cur) |c| : (cur = c.parent) {
            if (!c.flags.enabled) target = c.parent;
        }
        return target;
    }

    // ------------------------------------------------------------ routing

    fn deliver(self: *Ui, w: *Widget, ctx: *ev.EventContext, e: Event) void {
        _ = self;
        w.vtable.event(w, ctx, e.localized(w.absoluteOrigin()));
    }

    /// Sends `e` to `w` alone.
    pub fn deliverDirect(self: *Ui, w: *Widget, e: Event) void {
        var ctx: ev.EventContext = .{ .ui = self, .target = w, .phase = .target };
        self.deliver(w, &ctx, e);
    }

    /// Tunnels `e` from the root to `target`, then bubbles it back up. Returns whether a
    /// widget handled it.
    pub fn route(self: *Ui, target: *Widget, e: Event) bool {
        var path: [max_depth]*Widget = undefined;
        var n: usize = 0;
        var cur: ?*Widget = target;
        while (cur) |c| : (cur = c.parent) {
            if (n == max_depth) break;
            path[n] = c;
            n += 1;
        }
        const version = self.tree_version;
        var ctx: ev.EventContext = .{ .ui = self, .target = target, .phase = .tunnel };
        var i = n;
        while (i > 1) {
            i -= 1;
            self.deliver(path[i], &ctx, e);
            if (ctx.handled or version != self.tree_version) return true;
        }
        ctx.phase = .target;
        self.deliver(target, &ctx, e);
        if (ctx.handled or version != self.tree_version) return true;
        ctx.phase = .bubble;
        for (path[1..n]) |w| {
            self.deliver(w, &ctx, e);
            if (ctx.handled or version != self.tree_version) return true;
        }
        return false;
    }

    // ------------------------------------------------------------ hover, capture, focus

    fn setHover(self: *Ui, new: ?*Widget) void {
        if (new == self.hovered) return;
        const version = self.tree_version;
        // Leave the old chain up to the common ancestor.
        var cur = self.hovered;
        while (cur) |c| : (cur = c.parent) {
            if (new) |n| if (c.isAncestorOrSelf(n)) break;
            c.flags.hovered = false;
            self.deliverDirect(c, .pointer_leave);
            if (version != self.tree_version) return;
        }
        self.hovered = new;
        // Enter the new chain from the top down.
        var path: [max_depth]*Widget = undefined;
        var n: usize = 0;
        cur = new;
        while (cur) |c| : (cur = c.parent) {
            if (c.flags.hovered or n == max_depth) break;
            path[n] = c;
            n += 1;
        }
        while (n > 0) {
            n -= 1;
            path[n].flags.hovered = true;
            self.deliverDirect(path[n], .pointer_enter);
            if (version != self.tree_version) break;
        }
        self.updateCursor();
        self.invalidate();
    }

    /// Clears the hover state (the pointer left, or the window is hiding).
    pub fn setHoverNone(self: *Ui) void {
        self.setHover(null);
    }

    /// Re-applies the pointer shape (call after changing a widget's `cursor` while hovered).
    pub fn updateCursor(self: *Ui) void {
        const w = self.window orelse return;
        var cur = self.captured orelse self.hovered;
        while (cur) |c| : (cur = c.parent) {
            if (c.cursor) |shape| return w.setCursor(shape);
        }
        w.setCursor(.arrow);
    }

    /// Takes pointer capture away from whoever has it (they get capture_lost).
    pub fn releaseCapture(self: *Ui) void {
        const c = self.captured orelse return;
        self.captured = null;
        self.deliverDirect(c, .capture_lost);
    }

    /// Moves keyboard focus (null clears it).
    pub fn setFocus(self: *Ui, w: ?*Widget) void {
        if (w == self.focused) return;
        const version = self.tree_version;
        if (self.focused) |old| {
            // Commit a composition in progress while its widget still has focus.
            if (old.flags.text_input) if (self.window) |win| win.finishIme();
            if (version != self.tree_version or self.focused != old) return; // the commit moved focus or mutated the tree
            self.focused = null;
            old.flags.focused = false;
            self.deliverDirect(old, .focus_out);
            if (version != self.tree_version or self.focused != null) return;
        }
        if (w) |new| {
            self.focused = new;
            new.flags.focused = true;
            self.deliverDirect(new, .focus_in);
            if (version == self.tree_version and self.focused == new) new.bringIntoView();
        }
        if (self.window) |win| win.setImeEnabled(if (self.focused) |f| f.flags.text_input else false);
        if (self.focused != null and self.focused == w) self.notifyFocus();
        self.invalidate();
    }

    // ------------------------------------------------------------ accessibility

    /// The widget tree as assistive technology sees it.
    pub fn accessTree(self: *Ui) a11y.Tree {
        return a11y_tree.tree(self);
    }

    /// The accessibility node of `w` (or of one of its items).
    pub fn a11yNode(self: *Ui, w: *Widget, item: u64) a11y.Node {
        return a11y_tree.nodeOf(self, w, item);
    }

    fn a11yListening(self: *Ui) ?*platform.Window {
        const win = self.window orelse return null;
        return if (win.accessibleListening()) win else null;
    }

    fn notifyFocus(self: *Ui) void {
        const win = self.a11yListening() orelse return;
        if (a11y_tree.focusNode(self)) |n| win.notifyAccessible(.{ .focus = n });
    }

    pub fn a11yChanged(self: *Ui, w: *Widget, item: u64, change: a11y.Change) void {
        const win = self.a11yListening() orelse return;
        win.notifyAccessible(.{ .property = .{ .node = self.a11yNode(w, item), .change = change } });
    }

    pub fn a11yItemMoved(self: *Ui, w: *Widget) void {
        if (self.focused == w) return self.notifyFocus();
        const win = self.a11yListening() orelse return;
        const it = w.vtable.items orelse return;
        if (it.focused(w)) |x| win.notifyAccessible(.{ .selected = self.a11yNode(w, x) });
    }

    pub fn a11yNotify(self: *Ui, n: a11y.Notification) void {
        const win = self.a11yListening() orelse return;
        win.notifyAccessible(n);
    }

    /// Tells the input method where the caret is (window coordinates), so its candidate
    /// list opens next to it.
    pub fn setImeCaret(self: *Ui, r: Rect) void {
        if (self.window) |w| w.setImeCaret(r);
    }

    // ------------------------------------------------------------ timers

    /// Sends `w` a `timer` event every `ms` milliseconds until stopTimer (or until `w`
    /// leaves the tree). Returns the timer's id.
    pub fn startTimer(self: *Ui, w: *Widget, ms: u32) usize {
        const win = self.window orelse return 0;
        const id = self.next_timer;
        self.timers.append(self.gpa, .{ .id = id, .widget = w }) catch return 0;
        self.next_timer += 1;
        win.startTimer(id, ms);
        return id;
    }

    /// The timer `id` is running (0 never is).
    pub fn hasTimer(self: *const Ui, id: usize) bool {
        if (id == 0) return false;
        for (self.timers.items) |t| if (t.id == id) return true;
        return false;
    }

    pub fn stopTimer(self: *Ui, id: usize) void {
        for (self.timers.items, 0..) |t, i| if (t.id == id) {
            _ = self.timers.swapRemove(i);
            if (self.window) |win| win.stopTimer(id);
            return;
        };
    }

    // ------------------------------------------------------------ popups

    /// Registers an open popup belonging to `owner`: `callback` runs (once) when the user
    /// clicks or scrolls outside `owner`, or the window deactivates, moves or resizes.
    pub fn setDismiss(self: *Ui, owner: *Widget, callback: Callback(*Widget)) void {
        self.setDismissEx(.{ .owner = owner, .callback = callback });
    }

    pub fn setDismissEx(self: *Ui, d: Dismiss) void {
        if (self.dismiss) |old| if (old.owner != d.owner) self.dismissPopup();
        self.dismiss = d;
    }

    /// Unregisters `owner`'s popup (it closed by itself).
    pub fn clearDismiss(self: *Ui, owner: *Widget) void {
        if (self.dismiss) |d| if (d.owner == owner) {
            self.dismiss = null;
        };
    }

    /// Closes the open popup, if any.
    pub fn dismissPopup(self: *Ui) void {
        const d = self.dismiss orelse return;
        self.dismiss = null;
        d.callback.call(d.owner);
    }

    fn dismissUnlessInside(self: *Ui, hit: ?*Widget) void {
        const d = self.dismiss orelse return;
        if (!d.anywhere) if (hit) |h| if (d.owner.isAncestorOrSelf(h)) return;
        self.dismissPopup();
    }

    // ------------------------------------------------------------ keyboard grab

    /// Sends every key_down, key_up and text event to `handler` (and nowhere else) until
    /// `releaseKeys(owner)`, or until `owner` leaves the tree. If the window loses focus
    /// first, `handler` gets `key_grab_lost`.
    pub fn grabKeys(self: *Ui, owner: *Widget, handler: Callback(Event)) void {
        self.key_grab = .{ .owner = owner, .handler = handler };
    }

    pub fn releaseKeys(self: *Ui, owner: *Widget) void {
        if (self.key_grab) |g| if (g.owner == owner) {
            self.key_grab = null;
        };
    }

    // ------------------------------------------------------------ posted work

    /// Runs `cb` after the current event has been handled (from the message loop). Use it
    /// for work that may tear down the widget or window handling the event.
    pub fn post(self: *Ui, cb: Callback(*Ui)) void {
        const w = self.window orelse return;
        self.posted.append(self.gpa, cb) catch return;
        if (self.posted.items.len == 1) w.startTimer(post_timer, 0);
    }

    /// Runs the posted callbacks now (the message loop does this; tests call it).
    pub fn runPosted(self: *Ui) void {
        if (self.window) |w| w.stopTimer(post_timer);
        // Move the queue onto the stack before running: a callback may destroy `self`.
        const gpa = self.gpa;
        var batch = self.posted;
        self.posted = .empty;
        defer batch.deinit(gpa);
        for (batch.items) |cb| cb.call(self);
    }

    // ------------------------------------------------------------ tooltips

    fn tipTarget(hit: ?*Widget) ?*Widget {
        var cur = hit;
        while (cur) |c| : (cur = c.parent) if (c.tooltip != null) return c;
        return null;
    }

    /// The pointer is over `hit` at `pos`: (re)arm the tooltip if it belongs to someone new.
    fn trackTip(self: *Ui, hit: ?*Widget, pos: Point) void {
        const target = tipTarget(hit);
        if (target == self.tip_owner) {
            if (self.tip_waiting) self.tip_pos = pos;
            return;
        }
        self.hideTip();
        self.tip_owner = target;
        self.tip_pos = pos;
        if (target != null) if (self.window) |w| {
            w.startTimer(tip_timer, tip_delay_ms);
            self.tip_waiting = true;
        };
    }

    /// Hides the tooltip; it comes back only after the pointer moves to another widget.
    pub fn hideTip(self: *Ui) void {
        if (self.window) |w| {
            if (self.tip_waiting) w.stopTimer(tip_timer);
            if (self.tip_shown) w.stopTimer(tip_hide_timer);
        }
        self.tip_waiting = false;
        if (self.tip_shown) {
            self.tip_shown = false;
            if (self.tip) |t| if (t.window) |tw| tw.hide();
        }
    }

    fn showTip(self: *Ui) void {
        self.tip_waiting = false;
        const owner = self.tip_owner orelse return;
        const text = owner.tooltip orelse return;
        const win = self.window orelse return;
        if (self.tip == null) {
            const body = TipBody.create(self.gpa) catch return;
            const t = Ui.create(self.gpa, self.platform, .{ .window = .{
                .title = "",
                .width = 10,
                .height = 10,
                .kind = .popup,
                .owner = win,
                .click_through = true,
            } }) catch {
                body.base.destroy();
                return;
            };
            t.follow = self;
            t.setRoot(&body.base);
            self.tip = t;
        }
        const t = self.tip.?;
        const tw = t.window orelse return; // destroyed along with our window
        const root = t.root orelse return;
        const body = root.as(TipBody);
        t.theme = self.theme;
        body.setText(text) catch return;
        const size = body.preferredSize(t);
        // Below the pointer, clear of the cursor.
        _ = tw.showPopup(.{ .x = self.tip_pos.x, .y = self.tip_pos.y, .w = 1, .h = 22 }, size, .below);
        t.invalidateLayout();
        self.tip_shown = true;
        win.startTimer(tip_hide_timer, tip_duration_ms);
    }

    /// `w`'s tooltip text changed (or was removed).
    pub fn tooltipChanged(self: *Ui, w: *Widget) void {
        if (self.tip_owner != w) return;
        if (w.tooltip == null) {
            self.hideTip();
            self.tip_owner = null;
        } else if (self.tip_shown) {
            self.showTip();
        }
    }

    /// The tooltip text currently shown, if any (for tests).
    pub fn shownTooltip(self: *const Ui) ?[]const u8 {
        if (!self.tip_shown) return null;
        const t = self.tip orelse return null;
        const root = t.root orelse return null;
        return root.as(TipBody).text.items;
    }

    // ------------------------------------------------------------ context menus

    /// Opens the context menu of `from` or its nearest ancestor that has one, at `pos`
    /// (window coordinates).
    pub fn openContextMenu(self: *Ui, from: ?*Widget, pos: Point) bool {
        self.hideTip();
        var cur = from;
        while (cur) |c| : (cur = c.parent) if (c.context_menu) |m| {
            m.show(m.ctx, c, pos);
            return true;
        };
        return false;
    }

    // ------------------------------------------------------------ accelerators

    fn findAccelerator(self: *Ui, w: *Widget, k: platform.KeyEvent) bool {
        if (!w.flags.visible or !w.flags.enabled) return false;
        if (w.vtable.accelerator) |f| if (f(w, self, k)) return true;
        for (w.children.items) |c| if (self.findAccelerator(c, k)) return true;
        return false;
    }

    fn findMenuKey(self: *Ui, w: *Widget) bool {
        if (!w.flags.visible or !w.flags.enabled) return false;
        if (w.vtable.menu_key) |f| if (f(w, self)) return true;
        for (w.children.items) |c| if (self.findMenuKey(c)) return true;
        return false;
    }

    /// Alt alone or F10: hands the keyboard to the menu bar, if there is one.
    pub fn menuKey(self: *Ui) bool {
        const root = self.root orelse return false;
        return self.findMenuKey(root);
    }

    /// Moves focus to the next (or previous) focusable widget in tree order, wrapping.
    pub fn moveFocus(self: *Ui, forward: bool) void {
        var list: std.ArrayList(*Widget) = .empty;
        defer list.deinit(self.gpa);
        if (self.root) |r| collectFocusable(self.gpa, r, &list) catch return;
        if (list.items.len == 0) return;
        const n = list.items.len;
        const at: ?usize = if (self.focused) |f| std.mem.indexOfScalar(*Widget, list.items, f) else null;
        const next = if (at) |i|
            (if (forward) (i + 1) % n else (i + n - 1) % n)
        else if (forward) 0 else n - 1;
        self.setFocus(list.items[next]);
    }

    fn collectFocusable(gpa: std.mem.Allocator, w: *Widget, list: *std.ArrayList(*Widget)) !void {
        if (!w.flags.visible or !w.flags.enabled) return;
        if (w.flags.focusable) try list.append(gpa, w);
        for (w.children.items) |c| try collectFocusable(gpa, c, list);
    }

    fn findAccessKey(w: *Widget, key: u8) ?*Widget {
        if (!w.flags.visible or !w.flags.enabled) return null;
        if (w.access_key == key) return w;
        for (w.children.items) |c| if (findAccessKey(c, key)) |found| return found;
        return null;
    }

    /// Runs the access key `key` (lowercase): activates or focuses its widget.
    pub fn accessKey(self: *Ui, key: u8) bool {
        const root = self.root orelse return false;
        const w = findAccessKey(root, key) orelse return false;
        self.focus_visible = true;
        if (w.vtable.activate) |act| {
            act(w, self);
        } else if (w.flags.focusable) {
            self.setFocus(w);
        } else return false;
        return true;
    }

    /// A subtree is leaving the tree: drop every reference into it.
    pub fn forget(self: *Ui, w: *Widget) void {
        self.tree_version += 1;
        if (self.a11y_ids.count() > 0) a11y_tree.forget(self, w);
        if (self.root == w) self.root = null;
        if (self.hovered) |h| if (w.isAncestorOrSelf(h)) {
            self.hovered = w.parent;
        };
        if (self.captured) |c| if (w.isAncestorOrSelf(c)) {
            self.captured = null;
        };
        if (self.focused) |f| if (w.isAncestorOrSelf(f)) {
            self.focused = null;
            f.flags.focused = false;
            if (self.window) |win| win.setImeEnabled(false);
        };
        var i: usize = 0;
        while (i < self.timers.items.len) {
            const t = self.timers.items[i];
            if (w.isAncestorOrSelf(t.widget)) {
                _ = self.timers.swapRemove(i);
                if (self.window) |win| win.stopTimer(t.id);
            } else i += 1;
        }
        if (self.dismiss) |d| if (w.isAncestorOrSelf(d.owner)) {
            self.dismiss = null;
        };
        if (self.key_grab) |g| if (w.isAncestorOrSelf(g.owner)) {
            self.key_grab = null;
        };
        if (self.tip_owner) |t| if (w.isAncestorOrSelf(t)) {
            self.hideTip();
            self.tip_owner = null;
        };
        self.invalidateLayout();
    }

    /// A subtree was hidden or disabled: it loses capture and focus.
    pub fn forgetInteraction(self: *Ui, w: *Widget) void {
        if (self.captured) |c| if (w.isAncestorOrSelf(c)) self.releaseCapture();
        if (self.focused) |f| if (w.isAncestorOrSelf(f)) self.setFocus(null);
    }

    // ------------------------------------------------------------ platform events

    fn onPlatformEvent(self: *Ui, w: *platform.Window, e: platform.Event) void {
        if (self.window == null) self.window = w; // events during Window.create
        switch (e) {
            .paint => |c| self.paint(c),
            .resized, .scale_changed => {
                self.hideTip();
                self.dismissPopup();
                self.invalidateLayout();
            },
            .moved => {
                self.hideTip();
                self.dismissPopup();
            },
            .timer => |id| if (id == tip_timer) {
                w.stopTimer(tip_timer);
                self.showTip();
            } else if (id == tip_hide_timer) {
                self.hideTip();
            } else if (id == post_timer) {
                self.runPosted();
            } else for (self.timers.items) |t| if (t.id == id) {
                self.deliverDirect(t.widget, .{ .timer = id });
                break;
            },
            .ime_composition => |c| if (self.focused) |f| {
                _ = self.route(f, .{ .ime_composition = c });
            },
            .ime_end => if (self.focused) |f| {
                _ = self.route(f, .ime_end);
            },
            .theme_changed => {
                self.syncTheme();
                self.invalidateLayout();
            },
            .close_requested => |cancel| self.on_close_requested.call(cancel),
            .files_dropped => |d| {
                self.hideTip();
                self.dismissPopup();
                self.on_files_dropped.call(d);
            },
            .destroyed => {
                self.window = null;
                self.tip_waiting = false;
                self.tip_shown = false;
                if (self.root) |r| r.destroy();
                self.on_closed.call(self);
            },
            .pointer_move => |m| {
                if (self.captured) |cap| {
                    // Skip full-tree hitTest (and its layoutIfNeeded) while captured so drags
                    // defer layout to paint. Still keep `hovered` accurate on the captured widget.
                    self.setHover(if (widgetContains(cap, m.pos)) cap else null);
                    if (self.captured) |t| _ = self.route(t, .{ .pointer_move = m });
                    return;
                }
                var hit = interactive(self.hitTest(m.pos));
                const version = self.tree_version;
                self.setHover(hit);
                if (version != self.tree_version) hit = interactive(self.hitTest(m.pos));
                if (!m.buttons.any()) self.trackTip(self.hitTest(m.pos), m.pos);
                if (hit) |t| _ = self.route(t, .{ .pointer_move = m });
            },
            .pointer_leave => {
                self.hideTip();
                self.tip_owner = null;
                if (self.captured == null) self.setHover(null);
            },
            .capture_lost => {
                self.buttons = .{};
                self.releaseCapture();
            },
            .pointer_down => |b| {
                self.buttons.set(b.button, true);
                self.hideTip();
                self.alt_alone = false;
                self.show_access_keys = false;
                var hit = interactive(self.hitTest(b.pos));
                var version = self.tree_version;
                self.dismissUnlessInside(hit);
                if (version != self.tree_version) {
                    hit = interactive(self.hitTest(b.pos));
                    version = self.tree_version;
                }
                self.setHover(hit);
                if (version != self.tree_version) {
                    hit = interactive(self.hitTest(b.pos));
                    version = self.tree_version;
                }
                if (b.button == .left) {
                    self.focus_visible = false;
                    var cur = hit;
                    while (cur) |c| : (cur = c.parent) if (c.flags.focusable) {
                        self.setFocus(c);
                        break;
                    };
                    if (version != self.tree_version) {
                        hit = interactive(self.hitTest(b.pos));
                        version = self.tree_version;
                    }
                }
                const handled = if (hit) |t| self.route(t, .{ .pointer_down = b }) else false;
                if (!handled and version == self.tree_version)
                    self.on_unhandled_input.call(.{ .input = .{ .pointer_down = b }, .target = hit });
            },
            .pointer_up => |b| {
                self.buttons.set(b.button, false);
                const hit = interactive(self.hitTest(b.pos));
                const target = self.captured orelse hit;
                const version = self.tree_version;
                const handled = if (target) |t| self.route(t, .{ .pointer_up = b }) else false;
                if (!self.buttons.any()) self.captured = null;
                if (b.button == .right and !handled and version == self.tree_version) {
                    _ = self.openContextMenu(hit, b.pos);
                }
                self.setHover(if (version == self.tree_version) hit else interactive(self.hitTest(b.pos)));
                self.updateCursor();
            },
            .wheel => |wh| {
                self.hideTip();
                var hit = interactive(self.hitTest(wh.pos));
                const version = self.tree_version;
                self.dismissUnlessInside(hit);
                if (version != self.tree_version) hit = interactive(self.hitTest(wh.pos));
                if (hit) |t| _ = self.route(t, .{ .wheel = wh });
            },
            .key_down => |k| self.keyDown(k),
            .key_up => |k| {
                if (self.key_grab) |g| {
                    g.handler.call(.{ .key_up = k });
                    return;
                }
                const alone = k.key == .alt and self.alt_alone;
                self.alt_alone = false;
                if (k.key == .alt and self.show_access_keys) {
                    self.show_access_keys = false;
                    self.invalidate();
                }
                if (self.focused orelse self.root) |t| _ = self.route(t, .{ .key_up = k });
                if (alone) _ = self.menuKey();
            },
            .text => |cp| {
                if (self.key_grab) |g| {
                    g.handler.call(.{ .text = cp });
                } else if (self.focused) |f| {
                    _ = self.route(f, .{ .text = cp });
                }
            },
            .focus_changed => |focused| {
                self.window_focused = focused;
                if (!focused) {
                    self.buttons = .{};
                    self.hideTip();
                    self.releaseCapture();
                    self.show_access_keys = false;
                    self.alt_alone = false;
                    if (self.key_grab) |g| {
                        self.key_grab = null;
                        g.handler.call(.key_grab_lost);
                    }
                    self.dismissPopup();
                }
                self.invalidate();
            },
        }
    }

    fn keyDown(self: *Ui, k: platform.KeyEvent) void {
        self.hideTip();
        if (self.key_grab) |g| {
            g.handler.call(.{ .key_down = k });
            return;
        }
        if (k.key == .alt) {
            if (!k.repeat) self.alt_alone = true;
        } else self.alt_alone = false;
        if (k.key == .alt and !self.show_access_keys) {
            self.show_access_keys = true;
            self.invalidate();
        }
        const version = self.tree_version;
        if (self.focused orelse self.root) |t| if (self.route(t, .{ .key_down = k })) return;
        if (version != self.tree_version) return;

        if (self.root) |r| if (k.key != .alt and self.findAccelerator(r, k)) return;
        if (k.key == .f10 and k.mods.only(.{})) {
            if (self.menuKey()) return;
        }
        // Shift+F10 or the menu key: the focused widget's context menu.
        if ((k.key == .f10 and k.mods.only(.{ .shift = true })) or (k.key == .menu and k.mods.only(.{}))) {
            const f = self.focused orelse self.root orelse return;
            const b = f.absoluteBounds();
            _ = self.openContextMenu(f, .{ .x = b.x + @min(8, b.w), .y = b.y + @min(b.h, 24) });
            return;
        }

        if (k.key == .tab and !k.mods.ctrl and !k.mods.alt) {
            self.focus_visible = true;
            self.moveFocus(!k.mods.shift);
            return;
        }
        if (k.mods.alt and !k.mods.ctrl) {
            if (keyChar(k.key)) |ch| {
                if (self.accessKey(ch)) {
                    self.show_access_keys = false;
                    self.invalidate();
                    return;
                }
            }
        }
        if (k.key == .alt) return;
        self.on_unhandled_input.call(.{ .input = .{ .key_down = k }, .target = self.focused orelse self.root });
    }
};

/// The ASCII character a letter or digit key types (lowercase).
pub fn keyChar(key: platform.Key) ?u8 {
    const i = @backingInt(key);
    if (i >= @backingInt(platform.Key.a) and i <= @backingInt(platform.Key.z)) return @intCast('a' + (i - @backingInt(platform.Key.a)));
    if (i >= @backingInt(platform.Key.digit_0) and i <= @backingInt(platform.Key.digit_9)) return @intCast('0' + (i - @backingInt(platform.Key.digit_0)));
    return null;
}

test keyChar {
    try std.testing.expectEqual('q', keyChar(.q).?);
    try std.testing.expectEqual('4', keyChar(.digit_4).?);
    try std.testing.expectEqual(null, keyChar(.enter));
}
