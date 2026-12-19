const std = @import("std");
pub const Terminal = @import("terminal.zig");
pub const grid = @import("grid.zig");
pub const colors = @import("colors.zig");
pub const Graphics = @import("graphics.zig");
pub const placeholder = @import("placeholder.zig").character;

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const size = Graphics.CellSize{ .width = 8, .height = 16 };
const red = "\x1b_Ga=T,f=24,i=42,s=1,v=1,C=1;/wAA\x1b\\";

test "redrawing identical text stays clean but changed styles and combining marks invalidate" {
    var term = try Terminal.init(std.testing.allocator, 25, 3, size, .{});
    defer term.deinit();
    const frame = "\x1b[Hready\x1b[K\r\n\x1b[31m红色\x1b[0m text\x1b[K";
    try term.feed("\x1b[?1049h\x1b[2J" ++ frame);
    const g = &term.screen().cells;
    for (0..2) |i| g.row(@intCast(i)).clean();
    try term.feed(frame);
    try expect(g.row(0).dirty_end == 0 and g.row(1).dirty_end == 0);
    try term.feed("\x1b[2;1H\x1b[32m红色");
    try expect(g.row(1).dirty_end == 4);
    try term.feed("\x1b[0m\x1b[Hready\u{301}");
    g.row(0).clean();
    try term.feed("\x1b[Hready");
    try expect(g.row(0).dirty_end == 5 and !g.row(0).hasMarks(4));
}

test "paste events are independent of bracketed paste and reset with terminal modes" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed("\x1b[?5522$p\x1b[?2004;5522h\x1b[?5522$p\x1b[?5522l\x1b[?5522$p");
    try expectEqualStrings("\x1b[?5522;2$y\x1b[?5522;1$y\x1b[?5522;2$y", term.replies.items);
    try expect(term.modes.paste and !term.modes.paste_events);
    try term.feed("\x1b[?5522h\x1bc");
    try expect(!term.modes.paste_events);
}

test "REP obeys the viewport bound, wrap mode and current style" {
    var term = try Terminal.init(std.testing.allocator, 35, 32, size, .{});
    defer term.deinit();
    try term.feed("\x1b[31m-\x1b[999999b");
    const g = &term.screen().cells;
    try expect(g.history == 1 and g.row(31).cells[0].cp == '-' and g.row(31).cells[1].cp == ' ');
    try expect(g.row(0).cells[0].style.fg == grid.Color.indexed(1));
    try term.feed("\x1b[?7l\x1b[H*\x1b[999999b");
    try expect(g.row(0).cells[34].cp == '*' and g.row(1).cells[0].cp == '-');
}

test "keyboard flags are scoped to the screen and survive screen clearing" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed("\x1b[>7u\x1b[?u\x1b[c");
    try expectEqualStrings("\x1b[?7u\x1b[?62;22c", term.replies.items);
    term.replies.clearRetainingCapacity();
    try term.feed("\x1b[?1049h\x1b[?u\x1b[>9u\x1b[=6;2u\x1b[=8;3u\x1b[?u");
    try term.feed("\x1b[=255u\x1b[?u\x1b[?1049l\x1b[?u\x1b[?1049h\x1b[?u");
    try expectEqualStrings("\x1b[?0u\x1b[?7u\x1b[?31u\x1b[?7u\x1b[?31u", term.replies.items);
    term.replies.clearRetainingCapacity();
    try term.feed("\x1b[<u\x1b[?u\x1b[?1049l\x1b[>9u\x1b[<2u\x1b[?u");
    try term.feed("\x1b[>7u\x1bc\x1b[?u\x1b[?1049h\x1b[?u");
    try expectEqualStrings("\x1b[?0u\x1b[?0u\x1b[?0u\x1b[?0u", term.replies.items);
}

test "keyboard stack overflow drops the oldest entry and underflow restores defaults" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    for (0..20) |_| try term.feed("\x1b[>1u");
    try term.feed("\x1b[>3u\x1b[<u\x1b[?u\x1b[<999u\x1b[?u");
    try expectEqualStrings("\x1b[?1u\x1b[?0u", term.replies.items);
    try term.feed("\x1b[2;3H\x1b[s\x1b[H\x1b[u");
    try expect(term.screen().cursor.x == 2 and term.screen().cursor.y == 1);
}

test "query precedes DA, neither stores nor replaces, Sixel DCS is ignored" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed(red);
    try term.feed("\x1b_Gi=42,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\\x1b[c\x1bPq#1;2;0;100;0~\x1b\\Z");
    try expectEqualStrings("\x1b_Gi=42;OK\x1b\\\x1b_Gi=42;OK\x1b\\\x1b[?62;22c", term.replies.items);
    const s = term.screen();
    try expect(s.graphics.images.count() == 1 and s.graphics.placements.items.len == 1);
    try expect(s.graphics.images.getPtr(42).?.animation.raster().pixels[0] == 0xffff0000);
    try expect(s.cells.row(0).cells[0].cp == 'Z' and s.cursor.x == 1);
}

test "chunks commit at the final cursor, capability probes do not interrupt, delete aborts" {
    var term = try Terminal.init(std.testing.allocator, 12, 4, size, .{});
    defer term.deinit();
    const gfx = &term.screen().graphics;
    try term.feed("\x1b_Ga=T,i=1,m=1,s=2,v=1,f=24,p=3;/wAA\x1b\\");
    try expect(gfx.images.count() == 0 and term.replies.items.len == 0);
    try term.feed("\x1b_Ga=q,i=31,e=T,C=1,U=1\x1b\\\x1b[3;5H");
    const tail = "\x1b_Gm=0;AAAA\x1b\\";
    for (tail) |b| try term.feed(&.{b});
    try expectEqualStrings("\x1b_Gi=31,e=T,C=1,U=1;OK\x1b\\\x1b_Gi=1,p=3;OK\x1b\\", term.replies.items);
    try expect(gfx.placements.items[0].position.?.x == 4 and gfx.placements.items[0].position.?.y == 2);
    try expect(term.screen().cursor.x == 5);
    try term.feed("\x1b_Ga=t,i=3,s=2,v=1,f=24,m=1;AAAA\x1b\\\x1b_Ga=d\x1b\\" ++ tail);
    try expect(!gfx.images.contains(3) and gfx.placements.items.len == 0);
}

test "image numbers, replacement, soft vs hard delete and quiet errors" {
    var term = try Terminal.init(std.testing.allocator, 12, 4, size, .{});
    defer term.deinit();
    const gfx = &term.screen().graphics;
    try term.feed("\x1b_GI=5,s=1,v=1,f=24;AAAA\x1b\\\x1b_GI=5,s=1,v=1,f=24;/wAA\x1b\\");
    try expectEqualStrings("\x1b_Gi=1,I=5;OK\x1b\\\x1b_Gi=2,I=5;OK\x1b\\", term.replies.items);
    term.replies.clearRetainingCapacity();
    try term.feed("\x1b_Ga=p,I=5,p=4,q=1\x1b\\\x1b_Ga=p,i=2,p=4,q=1,c=2\x1b\\");
    try expect(gfx.placements.items.len == 1 and gfx.placements.items[0].image == 2 and gfx.placements.items[0].cols == 2);
    try term.feed("\x1b_Ga=d,d=n,I=5\x1b\\\x1b_Ga=p,i=2,q=1\x1b\\\x1b_Ga=d,d=I,i=2\x1b\\");
    try expect(gfx.images.count() == 1 and gfx.images.contains(1));
    try term.feed("\x1b_Ga=p,i=2,q=2\x1b\\\x1b_Ga=p,i=2,q=1\x1b\\");
    try expectEqualStrings("\x1b_Gi=2;ENOENT:Image or frame not found\x1b\\", term.replies.items);
    try term.feed(red ++ "\x1b_Gi=42,s=1,v=1,f=24;AAAA\x1b\\");
    try expect(gfx.placements.items.len == 0 and gfx.images.getPtr(42).?.animation.raster().pixels[0] == 0xff000000);
}

test "scrollback, screen erase and alternate buffer isolate graphics" {
    var term = try Terminal.init(std.testing.allocator, 10, 2, size, .{});
    defer term.deinit();
    try term.feed(red ++ "\r\n\n\x1b[2J");
    try expect(term.screen().graphics.placements.items[0].position.?.y == -1);
    try term.feed("\x1b[?1049h" ++ red ++ "\x1b[2K");
    try expect(term.screen().graphics.placements.items.len == 1);
    try term.feed("\x1b[2J");
    try expect(term.screen().graphics.placements.items.len == 0);
    try term.feed("\x1b[?1049l");
    try expect(term.screen().graphics.placements.items.len == 1);
    try term.feed("\x1b[3J");
    try expect(term.screen().graphics.placements.items.len == 0);
}

test "virtual image spans inherit columns and relative placements follow parent lifetime" {
    var term = try Terminal.init(std.testing.allocator, 10, 4, size, .{});
    defer term.deinit();
    const s = term.screen();
    try term.feed("\x1b_Ga=T,i=42,p=6,U=1,c=2,r=1,s=1,v=1,f=24;AAAA\x1b\\");
    try term.feed("\x1b[38;5;42;58;5;6m\u{10eeee}\u{305}\u{10eeee}");
    try term.feed("\x1b_Ga=T,i=7,p=1,P=42,Q=6,H=1,s=1,v=1,f=24;/wAA\x1b\\");
    try s.graphics.prepare(&s.cells, 0);
    try expect(s.graphics.spans.items.len == 1 and s.graphics.spans.items[0].count == 2 and s.cursor.x == 2);
    try term.feed("\x1b_Ga=p,i=42,p=6,P=7,Q=1\x1b\\");
    try expect(std.mem.find(u8, term.replies.items, "ECYCLE:") != null);
    try term.feed("\x1b_Ga=d,d=I,i=42\x1b\\");
    try expect(s.graphics.images.count() == 0 and s.graphics.placements.items.len == 0);
}

test "an image at the right edge wraps immediately, C=1 suppresses all motion" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed(red ++ "\x1b[2;4H\x1b_Ga=p,i=42,q=2,c=7,r=2\x1b\\\x1b[6n");
    try term.feed("\x1b_Ga=p,i=42,q=2,C=1,c=10,r=5\x1b\\\x1b[6n");
    try expect(std.mem.endsWith(u8, term.replies.items, "\x1b[4;1R\x1b[4;1R"));
    try expect(term.screen().cells.history == 0);
}

test "frame acknowledgements identify the edited frame, playback does not echo a key" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed(red ++ "\x1b_Ga=f,i=42,s=1,v=1,f=24;AP8A\x1b\\\x1b_Ga=a,i=42,c=2\x1b\\\x1b[6n");
    try expectEqualStrings("\x1b_Gi=42;OK\x1b\\\x1b_Gi=42,r=2;OK\x1b\\\x1b[1;1R", term.replies.items);
    try expect(term.screen().graphics.images.getPtr(42).?.animation.raster().pixels[0] == 0xff00ff00);
}

test "shrinking the grid with cursor at home keeps the image with its text" {
    var term = try Terminal.init(std.testing.allocator, 10, 5, size, .{});
    defer term.deinit();
    try term.feed("\x1b[4;1H" ++ red ++ "A\r\nB\x1b[H");
    try term.resize(10, 2, size);
    const s = term.screen();
    try expect(s.cells.row(0).cells[0].cp == 'A' and s.graphics.placements.items[0].position.?.y == 0);
    try term.resize(10, 5, size);
    try expect(s.cells.row(3).cells[0].cp == 'A' and s.graphics.placements.items[0].position.?.y == 3);
}

test "invalid payloads and conflicting identifiers do not corrupt stored pixels" {
    var term = try Terminal.init(std.testing.allocator, 10, 4, size, .{});
    defer term.deinit();
    try term.feed(red ++ "\x1b_Ga=t,i=42,s=1,v=1;====\x1b\\\x1b_Gi=42,I=9;AAAA\x1b\\");
    try expect(std.mem.count(u8, term.replies.items, "EINVAL:") == 2);
    try expect(term.screen().graphics.images.getPtr(42).?.animation.raster().pixels[0] == 0xffff0000);
    try term.feed("\x1b_Ga=q,i=4294967295,f=32,s=4294967295,v=4294967295;AAAA\x1b\\");
    try expect(std.mem.find(u8, term.replies.items, "i=4294967295;E") != null);
}

test "OSC and terminal resets restore the user's palette, cursor and light-mode report" {
    var term = try Terminal.init(std.testing.allocator, 8, 3, size, .{
        .theme = .latte,
        .accent = .{ .named = .mauve },
        .cursor_color = 0x123456,
        .style = .block,
        .blink = false,
    });
    defer term.deinit();
    try term.feed("\x1b]4;4;#000000\x07\x1b]11;#000000\x07\x1b]12;#000000\x07\x1b[3 q");
    try expect(term.screen().caret.shape == .underline and term.screen().caret.blink and term.palette.caret == 0);
    try term.feed("\x1b]104;4\x07\x1b]111\x07\x1b]112\x07\x1b[0 q\x1b[?996n");
    try expect(term.palette.table[4] == 0x1e66f5 and term.palette.bg == 0xeff1f5 and term.palette.accent == 0x8839ef);
    try expect(term.palette.caret == 0x123456 and term.screen().caret.shape == .block and !term.screen().caret.blink);
    try expectEqualStrings("\x1b[?997;2n", term.replies.items);
    try term.feed("\x1b[5 q\x1b]10;#000000\x07\x1b]12;#ff0000\x07\x1bc");
    try expect(term.palette.fg == 0x4c4f69 and term.palette.caret == 0x123456 and term.screen().caret.shape == .block and !term.screen().caret.blink);
}

test "leaving an editor restores the shell caret before the file manager queries it again" {
    var term = try Terminal.init(std.testing.allocator, 12, 4, size, .{});
    defer term.deinit();
    const query = "\x1b[?12$p\x1bP$q q\x1b\\";
    const beam = "\x1b[?12;1$y\x1bP1$r5 q\x1b\\";
    for (query) |b| try term.feed(&.{b});
    try term.feed("\x1b[?1049h\x1b[?25l\x1b[0 q\x1b[?25h\x1b[?1049l");
    try term.feed("\x1b[?1049h\x1b[2 q\x1b[?12l" ++ query ++ "\x1b[?1049l" ++ query);
    try term.feed("\x1b[?1049h\x1b[2 q\x1b[?25l\x1b[?1049l" ++ query);
    try expectEqualStrings(beam ++ "\x1b[?12;2$y\x1bP1$r2 q\x1b\\" ++ beam ++ beam, term.replies.items);
    try expect(term.screen().caret.visible);
    term.replies.clearRetainingCapacity();
    // A shell can select its own style, distinct from the configured default.
    try term.feed("\x1b[4 q\x1b[?1049h\x1b[1 q\x1b[?1049h\x1b[?1049l" ++ query);
    try expectEqualStrings("\x1b[?12;2$y\x1bP1$r4 q\x1b\\", term.replies.items);
}

test "ASCII batching preserves wrapping, DEC graphics, inserts and the last column without autowrap" {
    var term = try Terminal.init(std.testing.allocator, 5, 4, size, .{});
    defer term.deinit();
    try term.feed("abcdefghijklmnopqrs\x1b[?7l12345678");
    const g = &term.screen().cells;
    try expect(g.row(0).wrapped and g.row(2).wrapped and !g.row(3).wrapped);
    try expect(g.row(3).cells[3].cp == 's' and g.row(3).cells[4].cp == '8');
    try term.feed("\x1b[H\x1b[4hXY\x1b[4l\x1b(0qxl\x1b(B");
    try expect(g.row(0).cells[0].cp == 'X' and g.row(0).cells[1].cp == 'Y');
    try expect(g.row(0).cells[2].cp == '─' and g.row(0).cells[3].cp == '│' and g.row(0).cells[4].cp == '┌');
}

test "Unicode batches preserve the last printable glyph and wrap before a split wide cell" {
    var t = try Terminal.init(std.testing.allocator, 5, 3, size, .{});
    defer t.deinit();
    try t.feed("\x1b[32m甲乙丙丁\x1b[b\x1b[6n");
    const g = &t.screen().cells;
    try expect(g.row(0).wrapped and g.row(1).wrapped);
    try expect(g.row(0).cells[2].cp == '乙' and g.row(0).cells[4].cp == ' ');
    try expect(g.row(1).cells[0].cp == '丙' and g.row(1).cells[1].width == 0);
    try expect(g.row(2).cells[0].cp == '丁' and g.row(2).cells[1].style.fg == grid.Color.indexed(2));
    try expectEqualStrings("\x1b[3;3R", t.replies.items);
    try t.feed("\x1b[?7l\x1b[H甲乙丙");
    try expect(g.row(0).cells[2].cp == ' ' and g.row(0).cells[3].cp == '丙' and g.row(0).cells[4].width == 0);
}

test "long mixed runs, incomplete UTF-8 and CRLF behave identically across PTY boundaries" {
    const alloc = std.testing.allocator;
    var whole = try Terminal.init(alloc, 17, 3, size, .{});
    defer whole.deinit();
    var split = try Terminal.init(alloc, 17, 3, size, .{});
    defer split.deinit();
    const run = "一二三四五六七八九十";
    const bytes = run ++ run ++ run ++ run ++ run ++ run ++ run ++ "λΩ\u{301}가界\x1b[31m红色\x1b[m\r\n" ++
        "abcdef\rXY\r\n01234567890123456789\x1b[4h界\x1b[4l\r\n单行\xe4\xb8\x1b[6n";
    try whole.feed(bytes);
    for (bytes) |b| try split.feed(&.{b});
    try expectEqualStrings("\x1b[3;6R", whole.replies.items);
    try expectEqualStrings(whole.replies.items, split.replies.items);
    const a = &whole.screen().cells;
    const b = &split.screen().cells;
    try expect(a.row(2).cells[4].cp == 0xfffd);
    for ("XYcdef", a.row(-1).cells[0..6]) |cp, cell| try expect(cell.cp == cp);
    try expect(a.history == b.history);
    for (0..a.history + a.rows) |i| {
        const y = @as(isize, @intCast(i)) - @as(isize, @intCast(a.history));
        const left = a.row(y);
        const right = b.row(y);
        try expect(left.wrapped == right.wrapped);
        try std.testing.expectEqualDeep(left.cells, right.cells);
        for (0..a.cols) |x| try std.testing.expectEqual(left.marksAt(x), right.marksAt(x));
    }
}

test "wide, combining, joined and ambiguous characters advance the cursor by terminal cells" {
    var term = try Terminal.init(std.testing.allocator, 12, 2, size, .{});
    defer term.deinit();
    try term.feed("A\u{301}界\u{3099}\u{915}\u{93e}\u{1f469}\u{200d}\u{1f4bb}Ω\x1b[6n");
    const row = term.screen().cells.row(0);
    try expect(row.marksAt(0)[0] == 0x301);
    try expect(row.cells[1].width == 2 and row.marksAt(1)[0] == 0x3099);
    try expect(row.marksAt(3)[0] == 0x93e);
    try expect(row.cells[4].width == 2 and row.marksAt(4)[1] == 0x1f4bb);
    try expect(row.cells[6].cp == 'Ω' and row.cells[6].width == 1);
    try expectEqualStrings("\x1b[1;8R", term.replies.items);
}

test "cursor editing, CJK wrap, margins, DSR, pixel reports and resize" {
    var term = try Terminal.init(std.testing.allocator, 4, 3, size, .{});
    defer term.deinit();
    try term.feed("abc中\xcc\x81\x1b[6n\x1b[14t\x1b[16t\x1b[18t");
    const s = term.screen();
    try expect(s.cells.row(0).wrapped and s.cells.row(1).cells[0].cp == '中' and s.cells.row(1).marksAt(0)[0] == 0x301);
    try expectEqualStrings("\x1b[2;3R\x1b[4;48;32t\x1b[6;16;8t\x1b[8;3;4t", term.replies.items);
    try term.feed("\x1b[2;3r\x1b[?6hAB\r\nXY\r\nZ");
    try expect(s.cells.row(0).cells[0].cp == 'a' and s.cells.row(1).cells[0].cp == 'X' and s.cells.history == 0);
    try term.resize(6, 4, .{ .width = 10, .height = 20 });
    try term.feed("\x1b[?1049h\x1b[4;6H!\x1b[?1049l\x1b[14t");
    try expect(std.mem.endsWith(u8, term.replies.items, "\x1b[4;80;60t"));
}
