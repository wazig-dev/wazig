//! WIT parser.
//!
//! Recursive-descent parser that consumes tokens from `lexer.zig` and
//! produces the AST in `ast.zig`. The parser uses an arena allocator
//! for all AST allocations.
//!
//! Supported grammar — sufficient to parse every `*.wit` file in
//! canonical `wasi-http@0.2.6` + `wasi-cli@0.2.6` + `wasi-io@0.2.6` +
//! `wasi-clocks@0.2.6` + `wasi-random@0.2.6` + `wasi-filesystem@0.2.6`
//! + `wasi-sockets@0.2.6` (see the file-by-file harness test below):
//!
//!   * `package <ns>:<name>[@<semver>];`
//!   * Nested package definitions, `package <ns>:<name>[@<semver>] { <items> }`,
//!     collected in `Document.nested`.
//!   * Doc comments (`///` and `/** … */`) attached to the next item.
//!   * `@<id>` and `@<id>(<args>?)` annotations on any item — treated
//!     as no-op metadata. Grammar within `(...)` is balanced-paren
//!     skipping; no string-literal values supported (canonical files
//!     use `@since(version = X.Y.Z)` / `@unstable(feature = id)` /
//!     bare `@deprecated`).
//!   * `interface <name> { <items> }`
//!   * `world <name> { <items> }`
//!   * Inside an interface: `type`, `record`, `variant`, `enum`,
//!     `flags`, `resource`, `<name>: func(...) [-> <type>];`,
//!     `use … . { … };`.
//!   * Inside a world: `import|export` of an interface ref, which can
//!     have a name (`import a: iface;`), named function, or inline
//!     interface; `use`; `include`; and all type definitions, including
//!     `resource`.
//!   * `use pkg:name/iface [as name];` outside of interfaces and worlds.
//!   * Resources: empty bodies (`resource R;`), `{}`-bodies with
//!     `constructor`, named methods, and `static` methods.
//!   * Getters and setters, `<name>: [static] get() -> <type>;` and
//!     `<name>: [static] set(<name>: <type>) [-> <type>];`, everywhere
//!     where `func` can be.
//!   * `func(p: T, …,)` — trailing comma in parameter lists.
//!   * Types: all primitives (`u8/u16/u32/u64`, `s8/s16/s32/s64`,
//!     `f32/f64`, `bool`, `char`, `string`); `list<T>`, `list<T, N>`,
//!     `map<K,V>`, `option<T>`, `result<T,E>` (and `result` /
//!     `result<_, E>`), `tuple<T,U,...>`, `own<R>`, `borrow<R>`,
//!     `stream<T>`, `future<T>`, `error-context`, named type
//!     references.
//!
//! Explicitly NOT supported yet:
//!   * String escapes inside `%` explicit identifiers (the lexer
//!     accepts them but identifier text is taken verbatim).
//!   * String-literal annotation args (`@deprecated("msg")`) —
//!     canonical wasi files don't use them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");
const resolver = @import("resolver.zig");
const wasi_canon = @import("wasi_canon.zig");

pub const ParseError = lexer.LexError || error{
    OutOfMemory,
    UnexpectedToken,
    /// The files are not of the same package.
    PackageDeclConflict,
    /// Two interfaces or worlds have the same name.
    DuplicateName,
};

pub const ParseDiagnostic = struct {
    /// The token type that triggered the error (if any).
    token: ?lexer.Token = null,
    /// The wrong part of the source, for `resolver.locate`.
    at: []const u8 = "",
    /// Human-readable message (e.g. "expected `}`, found `;`").
    msg: []const u8 = "",
};

/// Parses a WIT file, or the files that `resolver.combineWitSources` joined.
pub fn parse(
    allocator: Allocator,
    source: []const u8,
    diag: ?*ParseDiagnostic,
) ParseError!ast.Document {
    var files: std.ArrayList(resolver.WitSource) = .empty;
    var it = resolver.splitWitSources(source);
    while (it.next()) |file| try files.append(allocator, file);
    return parseFiles(allocator, files.items, diag);
}

/// Parses the files of one package. Only one of them needs a `package` line.
pub fn parseFiles(
    allocator: Allocator,
    files: []const resolver.WitSource,
    diag: ?*ParseDiagnostic,
) ParseError!ast.Document {
    const documents = try allocator.alloc(ast.Document, files.len);
    var first_package: ?usize = null;
    for (documents, files, 0..) |*document, file, i| {
        var p: Parser = .{
            .allocator = allocator,
            .lex = .init(file.text),
            .source = file.text,
            .pending_docs = "",
            .diag = diag,
            .lookahead = null,
        };
        document.* = try p.parseDocument();
        const package = document.package orelse continue;
        const first = first_package orelse {
            first_package = i;
            continue;
        };
        const other = documents[first].package.?;
        if (package.eql(other)) continue;
        if (diag) |d| d.* = .{
            .at = package.namespace,
            .msg = try std.fmt.allocPrint(allocator, "the package is '{f}', but in '{s}', it is '{f}'", .{
                package, files[first].path, other,
            }),
        };
        return error.PackageDeclConflict;
    }
    if (documents.len == 1) return documents[0];

    var items: std.ArrayList(ast.TopLevelItem) = .empty;
    var nested: std.ArrayList(ast.Document) = .empty;
    if (first_package) |first| std.mem.rotate(ast.Document, documents[0 .. first + 1], first);
    for (documents) |document| {
        for (document.items) |item| {
            for (items.items) |other| {
                if (item == .use or other == .use or !std.mem.eql(u8, item.name(), other.name())) continue;
                if (diag) |d| d.* = .{ .at = item.name(), .msg = try duplicateMessage(allocator, item) };
                return error.DuplicateName;
            }
            try items.append(allocator, item);
        }
        try nested.appendSlice(allocator, document.nested);
    }
    return .{
        .package = if (first_package != null) documents[0].package else null,
        .items = items.items,
        .nested = nested.items,
    };
}

fn duplicateMessage(allocator: Allocator, item: ast.TopLevelItem) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(allocator, "there is more than one interface or world '{s}'", .{item.name()});
}

/// The names that `use` gives to interfaces outside of interfaces and worlds.
const FileUses = struct {
    items: []const ast.TopLevelItem,

    pub fn map(uses: FileUses, ref: ast.InterfaceRef) ast.InterfaceRef {
        if (ref.package != null) return ref;
        for (uses.items) |item| {
            if (item == .use and std.mem.eql(u8, item.name(), ref.name)) return item.use.from;
        }
        return ref;
    }
};

const Parser = struct {
    allocator: Allocator,
    lex: lexer.Lexer,
    source: []const u8,
    /// Accumulated doc-comment text from the most recent run of
    /// `///` / `/** … */` lines, attached to the next item that
    /// supports docs. Cleared when the item consumes it.
    pending_docs: []const u8,
    diag: ?*ParseDiagnostic,
    /// One-token lookahead. We keep tokens read ahead of the current
    /// position here so multi-token productions (e.g. distinguishing
    /// a `func` literal from a type-named `func`) can backtrack.
    lookahead: ?lexer.Tok,

    fn failTok(self: *Parser, tok: lexer.Tok, comptime fmt: []const u8, args: anytype) ParseError {
        if (self.diag) |d| d.* = .{
            .token = tok.tag,
            .at = tok.span.slice(self.source),
            .msg = try std.fmt.allocPrint(self.allocator, fmt, args),
        };
        return error.UnexpectedToken;
    }

    /// `at` is a part of the source.
    fn failAt(self: *Parser, at: []const u8, comptime fmt: []const u8, args: anytype) ParseError {
        if (self.diag) |d| d.* = .{ .at = at, .msg = try std.fmt.allocPrint(self.allocator, fmt, args) };
        return error.UnexpectedToken;
    }

    fn failExpected(self: *Parser, found: lexer.Tok, expected: []const u8) ParseError {
        if (found.tag == .eof) return self.failTok(found, "expected {s}, found the end of the file", .{expected});
        return self.failTok(found, "expected {s}, found `{s}`", .{ expected, found.span.slice(self.source) });
    }

    fn peekTok(self: *Parser) ParseError!lexer.Tok {
        if (self.lookahead) |t| return t;
        const t = try self.lexTok();
        self.lookahead = t;
        return t;
    }

    fn nextTok(self: *Parser) ParseError!lexer.Tok {
        if (self.lookahead) |t| {
            self.lookahead = null;
            return t;
        }
        return self.lexTok();
    }

    fn lexTok(self: *Parser) ParseError!lexer.Tok {
        return self.lex.next() catch |err| {
            const d = self.diag orelse return err;
            const rest = self.source[self.lex.pos..];
            d.* = .{ .at = rest, .msg = switch (err) {
                error.UnterminatedBlockComment => "this comment has no end",
                error.EmptyExplicitId => "expected a name after `%`",
                error.UnexpectedChar => msg: {
                    if (std.ascii.isPrint(rest[0]))
                        break :msg try std.fmt.allocPrint(self.allocator, "unexpected character `{c}`", .{rest[0]});
                    const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
                    const char = rest[0..@min(len, rest.len)];
                    if (!std.unicode.utf8ValidateSlice(char))
                        break :msg try std.fmt.allocPrint(self.allocator, "expected UTF-8, found the byte 0x{x:0>2}", .{rest[0]});
                    break :msg try std.fmt.allocPrint(self.allocator, "unexpected character U+{X:0>4}", .{
                        std.unicode.utf8Decode(char) catch unreachable,
                    });
                },
            } };
            return err;
        };
    }

    fn nextNonDoc(self: *Parser) ParseError!lexer.Tok {
        while (true) {
            const t = try self.nextTok();
            switch (t.tag) {
                .doc_comment, .doc_block => self.addDocs(t),
                .at => try self.consumeAnnotationAfterAt(),
                else => return t,
            }
        }
    }

    /// Looks at the next token that is not a doc comment.
    fn peekNonDoc(self: *Parser) ParseError!lexer.Tok {
        while (true) {
            const t = try self.peekTok();
            switch (t.tag) {
                .doc_comment, .doc_block => self.addDocs(try self.nextTok()),
                else => return t,
            }
        }
    }

    fn addDocs(self: *Parser, t: lexer.Tok) void {
        // Concatenate doc text — keep only the most-recent
        // contiguous run. A non-doc, non-whitespace token
        // will reset this.
        if (self.pending_docs.len == 0) {
            self.pending_docs = t.span.slice(self.source);
        } else {
            // Multiple consecutive doc comments: extend
            // span to cover both. `pending_docs` is a sub-slice of `source`.
            const start: usize = @intFromPtr(self.pending_docs.ptr) - @intFromPtr(self.source.ptr);
            self.pending_docs = self.source[start..t.span.end];
        }
    }

    /// Drain any pending doc-comment tokens into `pending_docs`,
    /// leaving the next non-doc token in the lookahead. Matches
    /// `nextNonDoc`'s doc-accumulation semantics, but stops at the
    /// boundary instead of consuming the following non-doc token.
    /// Also transparently skips any annotations (`@<id>(<args>?)`)
    /// interleaved with the docs — annotations are no-op metadata
    /// for this parser scope, like `nextNonDoc` does.
    fn skipLeadingDocs(self: *Parser) ParseError!void {
        while (true) {
            const t = try self.peekTok();
            switch (t.tag) {
                .doc_comment, .doc_block => self.addDocs(try self.nextTok()),
                .at => {
                    _ = try self.nextTok();
                    try self.consumeAnnotationAfterAt();
                },
                else => return,
            }
        }
    }

    /// Consume one annotation body after `@` has already been read.
    /// Grammar:
    ///   `<id>` ( `(` <args> `)` )?
    /// where `<args>` is any token sequence with balanced parens —
    /// the parser does not interpret annotation values for this
    /// scope (canonical wasi files use `@since(version = X.Y.Z)`
    /// and `@unstable(feature = id)`; the encoder is gate-agnostic
    /// and treats all annotations as no-op metadata).
    fn consumeAnnotationAfterAt(self: *Parser) ParseError!void {
        const name_tok = try self.nextTok();
        switch (name_tok.tag) {
            .id, .explicit_id => {},
            // Keyword names are allowed as annotation tags too
            // (`@async` etc. — none used in upstream 0.2.6 today,
            // but cheap to tolerate).
            .kw_use, .kw_type, .kw_func, .kw_record, .kw_resource, .kw_flags, .kw_variant, .kw_enum, .kw_bool, .kw_string, .kw_option, .kw_result, .kw_future, .kw_stream, .kw_error_context, .kw_list, .kw_as, .kw_from, .kw_static, .kw_interface, .kw_tuple, .kw_import, .kw_export, .kw_world, .kw_package, .kw_constructor, .kw_async, .kw_include, .kw_with, .kw_own, .kw_borrow => {},
            else => return self.failExpected(name_tok, "a name after `@`"),
        }
        if (std.mem.eql(u8, name_tok.span.slice(self.source), "external-id"))
            return self.failTok(name_tok, "the annotation `@external-id` is not supported", .{});
        const peek = try self.peekTok();
        if (peek.tag != .lparen) return;
        _ = try self.nextTok();
        var depth: usize = 1;
        while (depth > 0) {
            const inner = try self.nextTok();
            switch (inner.tag) {
                .lparen => depth += 1,
                .rparen => depth -= 1,
                .eof => return self.failExpected(inner, "`)`"),
                else => {},
            }
        }
    }

    fn takeDocs(self: *Parser) []const u8 {
        const d = self.pending_docs;
        self.pending_docs = "";
        return d;
    }

    fn expect(self: *Parser, want: lexer.Token) ParseError!lexer.Tok {
        const t = try self.nextNonDoc();
        if (t.tag == want) return t;
        return self.failExpected(t, switch (want) {
            .eq => "`=`",
            .comma => "`,`",
            .colon => "`:`",
            .period => "`.`",
            .semicolon => "`;`",
            .lparen => "`(`",
            .rparen => "`)`",
            .lbrace => "`{`",
            .rbrace => "`}`",
            .lt => "`<`",
            .gt => "`>`",
            .slash => "`/`",
            .kw_func => "`func`",
            .kw_as => "`as`",
            .integer => "a number",
            else => unreachable,
        });
    }

    fn eatIf(self: *Parser, want: lexer.Token) ParseError!bool {
        const t = try self.peekNonDoc();
        if (t.tag == want) {
            _ = try self.nextTok();
            return true;
        }
        return false;
    }

    /// Reads what is after an item of a list in braces, and the `}` if there is no comma.
    fn isLastInBraces(self: *Parser) ParseError!bool {
        const t = try self.nextNonDoc();
        return switch (t.tag) {
            .comma => false,
            .rbrace => true,
            else => self.failExpected(t, "`,` or `}`"),
        };
    }

    fn parseDocument(self: *Parser) ParseError!ast.Document {
        var package: ?ast.PackageId = null;
        var items = std.ArrayList(ast.TopLevelItem).empty;
        var nested = std.ArrayList(ast.Document).empty;

        // Drain any leading doc comments into `pending_docs` without
        // consuming the first significant token. If a `package` decl
        // follows, the leading docs are discarded (PackageId carries
        // no doc field); if an item follows directly (no `package`),
        // the docs attach to that item as usual via `nextNonDoc` /
        // `takeDocs`.
        try self.skipLeadingDocs();
        const first = try self.peekTok();

        // Optional `package <ns>:<name>[@<semver>];`
        if (first.tag == .kw_package) {
            _ = self.takeDocs();
            _ = try self.nextNonDoc();
            const id = try self.parsePackageId();
            if (try self.eatIf(.lbrace)) {
                // Another file of the package has the declaration.
                try nested.append(self.allocator, try self.parseNestedPackage(id));
            } else {
                _ = try self.expect(.semicolon);
                package = id;
            }
        }

        while (true) {
            const t = try self.nextNonDoc();
            switch (t.tag) {
                .eof => break,
                // Nested package definition: `package <id> { <items> }`.
                .kw_package => {
                    _ = self.takeDocs();
                    const id = try self.parsePackageId();
                    _ = try self.expect(.lbrace);
                    try nested.append(self.allocator, try self.parseNestedPackage(id));
                },
                else => try self.parseTopLevelItem(t, &items),
            }
        }

        try self.finishItems(items.items);
        return .{
            .package = package,
            .items = try items.toOwnedSlice(self.allocator),
            .nested = try nested.toOwnedSlice(self.allocator),
        };
    }

    /// Handles what can only be done when all items of a file or nested package are known. A `use`
    /// is only for these items, and not for other files of the package.
    fn finishItems(self: *Parser, items: []ast.TopLevelItem) ParseError!void {
        for (items, 0..) |item, i| for (items[0..i]) |other| {
            if (!std.mem.eql(u8, item.name(), other.name())) continue;
            if (self.diag) |d| d.* = .{ .at = item.name(), .msg = try duplicateMessage(self.allocator, item) };
            return error.DuplicateName;
        };
        const uses: FileUses = .{ .items = items };
        for (items) |*item| switch (item.*) {
            .use => {},
            .interface => |*interface| interface.items = try ast.mapInterfaceItems(self.allocator, interface.items, uses),
            .world => |*world| {
                const world_items = try self.allocator.dupe(ast.WorldItem, world.items);
                for (world_items) |*world_item| world_item.* = try ast.mapWorldItem(self.allocator, world_item.*, uses);
                world.items = world_items;
            },
        };
    }

    /// Parses the rest of `package <id> { <items> }`, after the `{`.
    fn parseNestedPackage(self: *Parser, id: ast.PackageId) ParseError!ast.Document {
        var items = std.ArrayList(ast.TopLevelItem).empty;
        while (true) {
            const t = try self.nextNonDoc();
            switch (t.tag) {
                .rbrace => break,
                .eof => return self.failExpected(t, "`}`"),
                else => try self.parseTopLevelItem(t, &items),
            }
        }
        try self.finishItems(items.items);
        return .{ .package = id, .items = try items.toOwnedSlice(self.allocator) };
    }

    fn parseTopLevelItem(self: *Parser, t: lexer.Tok, items: *std.ArrayList(ast.TopLevelItem)) ParseError!void {
        switch (t.tag) {
            .kw_interface => {
                const iface = try self.parseInterface();
                try items.append(self.allocator, .{ .interface = iface });
            },
            .kw_world => {
                const w = try self.parseWorld();
                try items.append(self.allocator, .{ .world = w });
            },
            .kw_use => {
                const from = try self.parseInterfaceRef();
                const rename = if (try self.eatIf(.kw_as)) try self.parseId() else null;
                _ = try self.expect(.semicolon);
                try items.append(self.allocator, .{ .use = .{ .from = from, .rename = rename } });
            },
            else => return self.failExpected(t, "`interface`, `world`, `use` or `package`"),
        }
    }

    fn parsePackageId(self: *Parser) ParseError!ast.PackageId {
        const ns = try self.parseId();
        _ = try self.expect(.colon);
        const name = try self.parseId();
        var version: ?[]const u8 = null;
        if (try self.eatIf(.at)) {
            version = try self.parseSemverText();
        }
        return .{
            .namespace = ns,
            .name = name,
            .version = version,
        };
    }

    /// Parse the literal text of a semver (e.g. `0.1.0`, `1.2.3-beta.1`).
    /// We don't validate the structure — the encoder treats it as
    /// opaque text. Just consume tokens that could appear inside a
    /// semver string until we hit a delimiter (`;` or `/` or `.`+id).
    ///
    /// `.`, `-`, `+` are only consumed when followed by an id or
    /// integer; otherwise they're left for the caller. This matters
    /// for `use wasi:io/streams@0.2.6.{output-stream};` where the
    /// `.` between the version and `{` is a use-clause delimiter,
    /// not a semver continuation. We save and restore lexer/lookahead
    /// state so we can speculatively peek past the separator.
    fn parseSemverText(self: *Parser) ParseError![]const u8 {
        const first = try self.expect(.integer);
        const start = first.span.start;
        var end = first.span.end;
        while (true) {
            const t = try self.peekTok();
            switch (t.tag) {
                .period, .minus, .plus => {
                    const saved_pos = self.lex.pos;
                    const saved_lookahead = self.lookahead;
                    _ = try self.nextTok(); // consume sep
                    const after = try self.nextTok();
                    if (after.tag != .id and after.tag != .integer) {
                        // Not a semver continuation — rewind so the
                        // caller sees `t` (the separator) as the
                        // next token.
                        self.lex.pos = saved_pos;
                        self.lookahead = saved_lookahead;
                        break;
                    }
                    end = after.span.end;
                },
                else => break,
            }
        }
        return self.source[start..end];
    }

    fn parseInterface(self: *Parser) ParseError!ast.Interface {
        const docs = self.takeDocs();
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var items = std.ArrayList(ast.InterfaceItem).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const item = try self.parseInterfaceItem(t);
            try items.append(self.allocator, item);
        }
        return .{
            .docs = docs,
            .name = name,
            .items = try items.toOwnedSlice(self.allocator),
        };
    }

    fn parseInterfaceItem(self: *Parser, head: lexer.Tok) ParseError!ast.InterfaceItem {
        const docs = self.takeDocs();
        switch (head.tag) {
            .kw_use => {
                const u = try self.parseUse();
                return .{ .use = u };
            },
            .kw_type => {
                const td = try self.parseTypeAlias(docs);
                return .{ .type = td };
            },
            .kw_record => {
                const td = try self.parseRecord(docs);
                return .{ .type = td };
            },
            .kw_variant => {
                const td = try self.parseVariant(docs);
                return .{ .type = td };
            },
            .kw_enum => {
                const td = try self.parseEnum(docs);
                return .{ .type = td };
            },
            .kw_flags => {
                const td = try self.parseFlags(docs);
                return .{ .type = td };
            },
            .kw_resource => {
                const td = try self.parseResource(docs);
                return .{ .type = td };
            },
            .id, .explicit_id => {
                // `name: [async] func(...) [-> result];`
                const name = try self.identText(head, "a name");
                _ = try self.expect(.colon);
                const f = try self.parseFunc(try self.nextNonDoc(), false);
                _ = try self.expect(.semicolon);
                return .{ .func = .{ .docs = docs, .name = name, .func = f } };
            },
            else => return self.failExpected(head, "a function, a type, `use` or `}`"),
        }
    }

    fn parseTypeAlias(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        _ = try self.expect(.eq);
        const ty = try self.parseType();
        _ = try self.expect(.semicolon);
        return .{ .docs = docs, .name = name, .kind = .{ .alias = ty } };
    }

    fn parseRecord(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var fields = std.ArrayList(ast.Field).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const field_docs = self.takeDocs();
            const field_name = try self.identText(t, "the name of a field or `}`");
            _ = try self.expect(.colon);
            const ty = try self.parseType();
            try fields.append(self.allocator, .{ .docs = field_docs, .name = field_name, .type = ty });
            if (try self.isLastInBraces()) break;
        }
        return .{
            .docs = docs,
            .name = name,
            .kind = .{ .record = try fields.toOwnedSlice(self.allocator) },
        };
    }

    fn parseVariant(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var cases = std.ArrayList(ast.Case).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const case_docs = self.takeDocs();
            const case_name = try self.identText(t, "the name of a case or `}`");
            var payload: ?ast.Type = null;
            if (try self.eatIf(.lparen)) {
                payload = try self.parseType();
                _ = try self.expect(.rparen);
            }
            try cases.append(self.allocator, .{ .docs = case_docs, .name = case_name, .type = payload });
            if (try self.isLastInBraces()) break;
        }
        return .{
            .docs = docs,
            .name = name,
            .kind = .{ .variant = try cases.toOwnedSlice(self.allocator) },
        };
    }

    fn parseEnum(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var names = std.ArrayList([]const u8).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const n = try self.identText(t, "the name of a case or `}`");
            try names.append(self.allocator, n);
            if (try self.isLastInBraces()) break;
        }
        return .{
            .docs = docs,
            .name = name,
            .kind = .{ .@"enum" = try names.toOwnedSlice(self.allocator) },
        };
    }

    fn parseFlags(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var names = std.ArrayList([]const u8).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const n = try self.identText(t, "the name of a flag or `}`");
            try names.append(self.allocator, n);
            if (try self.isLastInBraces()) break;
        }
        return .{
            .docs = docs,
            .name = name,
            .kind = .{ .flags = try names.toOwnedSlice(self.allocator) },
        };
    }

    /// `resource <name> { (constructor(...) | <id>: [static] func(...) [-> T];)* }`
    fn parseResource(self: *Parser, docs: []const u8) ParseError!ast.TypeDef {
        const name = try self.parseId();
        // Resources without a body: `resource <name>;` — used in
        // canonical wasi-cli/terminal.wit etc. to declare a
        // resource that has no methods. Treat as an empty resource.
        if (try self.eatIf(.semicolon)) {
            return .{
                .docs = docs,
                .name = name,
                .kind = .{ .resource = &.{} },
            };
        }
        _ = try self.expect(.lbrace);
        var methods = std.ArrayList(ast.ResourceMethod).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const m_docs = self.takeDocs();
            switch (t.tag) {
                .kw_constructor => {
                    const f = try self.parseFuncSignature(false);
                    if (f.result) |result| if (!isConstructorResult(result, name))
                        return self.failTok(t, "a constructor can only return a `result` with its resource", .{});
                    _ = try self.expect(.semicolon);
                    try methods.append(self.allocator, .{
                        .docs = m_docs,
                        .kind = .constructor,
                        .name = "",
                        .func = f,
                    });
                },
                .id, .explicit_id => {
                    const m_name = try self.identText(t, "a name");
                    _ = try self.expect(.colon);
                    // Optional `static` / `async` modifiers before `func`
                    // (either order).
                    var kind: ast.ResourceMethodKind = .method;
                    var is_async = false;
                    var head = try self.nextNonDoc();
                    while (head.tag == .kw_static or head.tag == .kw_async) {
                        if (head.tag == .kw_static) kind = .static else is_async = true;
                        head = try self.nextNonDoc();
                    }
                    const f = try self.parseFunc(head, is_async);
                    _ = try self.expect(.semicolon);
                    try methods.append(self.allocator, .{
                        .docs = m_docs,
                        .kind = kind,
                        .name = m_name,
                        .func = f,
                    });
                },
                else => return self.failExpected(t, "a function, `constructor` or `}`"),
            }
        }
        return .{
            .docs = docs,
            .name = name,
            .kind = .{ .resource = try methods.toOwnedSlice(self.allocator) },
        };
    }

    fn isConstructorResult(result: ast.Type, resource: []const u8) bool {
        if (result != .result) return false;
        const ok = result.result.ok orelse return false;
        return switch (ok.*) {
            .name, .own => |name| std.mem.eql(u8, name, resource),
            else => false,
        };
    }

    /// Parses a function without its name. `is_async` is for an `async` in front of `head`.
    fn parseFunc(self: *Parser, head: lexer.Tok, is_async: bool) ParseError!ast.Func {
        switch (head.tag) {
            .kw_func => return self.parseFuncSignature(is_async),
            .kw_async => if (!is_async) return self.parseFunc(try self.nextNonDoc(), true),
            else => if (!is_async) if (try self.accessorAt(head)) |accessor| return self.parseAccessor(head, accessor),
        }
        return self.failExpected(head, "`func`");
    }

    /// `get` and `set` are not keywords. They can also be the name of an interface here.
    fn accessorAt(self: *Parser, t: lexer.Tok) ParseError!?ast.Accessor {
        if (t.tag != .id) return null;
        const accessor = std.meta.stringToEnum(ast.Accessor, t.span.slice(self.source)) orelse return null;
        return if ((try self.peekNonDoc()).tag == .lparen) accessor else null;
    }

    /// Parses what is after `get` or `set`. The encoder checks types that have a name.
    fn parseAccessor(self: *Parser, head: lexer.Tok, accessor: ast.Accessor) ParseError!ast.Func {
        const params = try self.parseParams();
        switch (accessor) {
            .get => if (params.len != 0) return self.failAt(params[0].name, "a getter cannot have parameters", .{}),
            .set => switch (params.len) {
                0 => return self.failTok(head, "a setter needs a parameter", .{}),
                1 => {},
                else => return self.failAt(params[1].name, "a setter can only have one parameter", .{}),
            },
        }
        var result: ?ast.Type = null;
        if (try self.eatIf(.arrow)) {
            const t = try self.nextNonDoc();
            result = try self.parseTypeFromTok(t);
            const is_allowed = switch (result.?) {
                .name => true,
                .result => |r| (r.ok != null) == (accessor == .get),
                else => accessor == .get,
            };
            if (!is_allowed) return self.failTok(t, "{s}", .{accessor.resultRule()});
        } else if (accessor == .get) {
            return self.failTok(head, "a getter has to return a value", .{});
        }
        return .{ .params = params, .result = result, .accessor = accessor };
    }

    fn parseFuncSignature(self: *Parser, is_async: bool) ParseError!ast.Func {
        const params = try self.parseParams();
        return .{
            .params = params,
            .result = if (try self.eatIf(.arrow)) try self.parseType() else null,
            .is_async = is_async,
        };
    }

    fn parseParams(self: *Parser) ParseError![]const ast.Param {
        _ = try self.expect(.lparen);
        var params = std.ArrayList(ast.Param).empty;
        if (!(try self.eatIf(.rparen))) {
            while (true) {
                const name_tok = try self.nextNonDoc();
                const param_name = try self.identText(name_tok, "the name of a parameter or `)`");
                _ = try self.expect(.colon);
                const ty = try self.parseType();
                try params.append(self.allocator, .{ .name = param_name, .type = ty });
                if (try self.eatIf(.comma)) {
                    // Trailing comma — closing `)` immediately
                    // after the comma is legal in canonical WIT
                    // (every multi-line func sig in wasi-* uses
                    // it). Treat as loop terminator.
                    if (try self.eatIf(.rparen)) break;
                    continue;
                }
                _ = try self.expect(.rparen);
                break;
            }
        }
        return params.toOwnedSlice(self.allocator);
    }

    fn parseType(self: *Parser) ParseError!ast.Type {
        const t = try self.nextNonDoc();
        return self.parseTypeFromTok(t);
    }

    fn parseTypeFromTok(self: *Parser, t: lexer.Tok) ParseError!ast.Type {
        return switch (t.tag) {
            .kw_bool => .bool,
            .kw_u8 => .u8,
            .kw_u16 => .u16,
            .kw_u32 => .u32,
            .kw_u64 => .u64,
            .kw_s8 => .s8,
            .kw_s16 => .s16,
            .kw_s32 => .s32,
            .kw_s64 => .s64,
            .kw_f32 => .f32,
            .kw_f64 => .f64,
            .kw_char => .char,
            .kw_string => .string,
            .kw_list => blk: {
                _ = try self.expect(.lt);
                const inner = try self.parseType();
                const len = if (try self.eatIf(.comma)) try self.parseListLen() else null;
                _ = try self.expect(.gt);
                const heap = try self.allocator.create(ast.Type);
                heap.* = inner;
                break :blk if (len) |n| .{ .fixed_list = .{ .element = heap, .len = n } } else .{ .list = heap };
            },
            .kw_option => blk: {
                _ = try self.expect(.lt);
                const inner = try self.parseType();
                _ = try self.expect(.gt);
                const heap = try self.allocator.create(ast.Type);
                heap.* = inner;
                break :blk .{ .option = heap };
            },
            .kw_result => blk: {
                // `result` (no body), `result<_, E>`, `result<T>`, `result<T, E>`.
                if (!(try self.eatIf(.lt))) break :blk ast.Type{ .result = .{ .ok = null, .err = null } };
                var ok: ?*const ast.Type = null;
                var err: ?*const ast.Type = null;
                const first = try self.nextNonDoc();
                if (first.tag != .kw_underscore) {
                    const ok_ty = try self.parseTypeFromTok(first);
                    const heap = try self.allocator.create(ast.Type);
                    heap.* = ok_ty;
                    ok = heap;
                }
                if (try self.eatIf(.comma)) {
                    const err_ty = try self.parseType();
                    const heap = try self.allocator.create(ast.Type);
                    heap.* = err_ty;
                    err = heap;
                }
                _ = try self.expect(.gt);
                break :blk ast.Type{ .result = .{ .ok = ok, .err = err } };
            },
            .kw_tuple => blk: {
                _ = try self.expect(.lt);
                var fields = std.ArrayList(ast.Type).empty;
                while (true) {
                    const ty = try self.parseType();
                    try fields.append(self.allocator, ty);
                    if (try self.eatIf(.comma)) {
                        // The last type can have a comma too.
                        if (try self.eatIf(.gt)) break;
                        continue;
                    }
                    _ = try self.expect(.gt);
                    break;
                }
                break :blk ast.Type{ .tuple = try fields.toOwnedSlice(self.allocator) };
            },
            .kw_own, .kw_borrow => blk: {
                _ = try self.expect(.lt);
                const name = try self.identText(try self.nextNonDoc(), "the name of a resource");
                _ = try self.expect(.gt);
                break :blk if (t.tag == .kw_own) ast.Type{ .own = name } else ast.Type{ .borrow = name };
            },
            .kw_future => blk: {
                // `future` (no payload) or `future<T>`.
                if (!(try self.eatIf(.lt))) break :blk ast.Type{ .future = null };
                const inner = try self.parseType();
                const heap = try self.allocator.create(ast.Type);
                heap.* = inner;
                _ = try self.expect(.gt);
                break :blk ast.Type{ .future = heap };
            },
            .kw_stream => blk: {
                // `stream` (no payload) or `stream<T>`.
                if (!(try self.eatIf(.lt))) break :blk ast.Type{ .stream = null };
                const element = try self.nextNonDoc();
                if (element.tag == .kw_char) return self.failTok(element, "a `stream` cannot have the type `char`", .{});
                const inner = try self.parseTypeFromTok(element);
                const heap = try self.allocator.create(ast.Type);
                heap.* = inner;
                _ = try self.expect(.gt);
                break :blk ast.Type{ .stream = heap };
            },
            .kw_error_context => ast.Type{ .error_context = {} },
            .id, .explicit_id => blk: {
                // `map` is not a keyword, because old WIT files can use it as a name.
                const is_map = t.tag == .id and std.mem.eql(u8, t.span.slice(self.source), "map");
                if (is_map and try self.eatIf(.lt)) break :blk try self.parseMap();
                break :blk .{ .name = try self.identText(t, "a type") };
            },
            else => return self.failExpected(t, "a type"),
        };
    }

    fn parseListLen(self: *Parser) ParseError!u32 {
        const t = try self.expect(.integer);
        const len = std.fmt.parseInt(u32, t.span.slice(self.source), 10) catch 0;
        if (len == 0) return self.failTok(t, "the length of a list has to be from 1 to 4294967295", .{});
        return len;
    }

    /// Parses the rest of `map<K, V>`, after the `<`.
    fn parseMap(self: *Parser) ParseError!ast.Type {
        const key_tok = try self.nextNonDoc();
        const key = try self.allocator.create(ast.Type);
        key.* = try self.parseTypeFromTok(key_tok);
        switch (key.*) {
            .bool, .u8, .u16, .u32, .u64, .s8, .s16, .s32, .s64, .char, .string => {},
            else => return self.failTok(key_tok, "the keys of a map have to be integers, `bool`, `char` or `string`", .{}),
        }
        _ = try self.expect(.comma);
        const value = try self.allocator.create(ast.Type);
        value.* = try self.parseType();
        _ = try self.expect(.gt);
        return .{ .map = .{ .key = key, .value = value } };
    }

    fn parseUse(self: *Parser) ParseError!ast.Use {
        // `use pkg:name/iface[@semver].{a, b as c};`
        // or  `use iface.{a};`  (in-package short form)
        const ref = try self.parseInterfaceRef();
        _ = try self.expect(.period);
        _ = try self.expect(.lbrace);
        var names = std.ArrayList(ast.UseName).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const n = try self.identText(t, "the name of a type or `}`");
            const rename = if (try self.eatIf(.kw_as)) try self.parseId() else null;
            try names.append(self.allocator, .{ .name = n, .rename = rename });
            if (try self.isLastInBraces()) break;
        }
        _ = try self.expect(.semicolon);
        return .{
            .from = ref,
            .names = try names.toOwnedSlice(self.allocator),
        };
    }

    fn parseInterfaceRef(self: *Parser) ParseError!ast.InterfaceRef {
        // Either `<id>` (in-package) or `<ns>:<name>/<iface>[@<semver>]` (qualified).
        const head_text = try self.parseId();
        const peek = try self.peekNonDoc();
        if (peek.tag == .colon) {
            // Qualified: ns is `head_text`.
            _ = try self.nextTok();
            const name_text = try self.parseId();
            _ = try self.expect(.slash);
            return self.parseInterfaceInPackage(head_text, name_text);
        }
        return .{ .name = head_text };
    }

    /// Parses the rest of `<ns>:<name>/<iface>[@<semver>]`, after the `/`.
    fn parseInterfaceInPackage(self: *Parser, namespace: []const u8, name: []const u8) ParseError!ast.InterfaceRef {
        const iface = try self.parseId();
        const version = if (try self.eatIf(.at)) try self.parseSemverText() else null;
        return .{
            .package = .{ .namespace = namespace, .name = name, .version = version },
            .name = iface,
        };
    }

    fn parseWorld(self: *Parser) ParseError!ast.World {
        const docs = self.takeDocs();
        const name = try self.parseId();
        _ = try self.expect(.lbrace);
        var items = std.ArrayList(ast.WorldItem).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const item = try self.parseWorldItem(t);
            try items.append(self.allocator, item);
        }
        return .{
            .docs = docs,
            .name = name,
            .items = try items.toOwnedSlice(self.allocator),
        };
    }

    fn parseWorldItem(self: *Parser, head: lexer.Tok) ParseError!ast.WorldItem {
        const docs = self.takeDocs();
        switch (head.tag) {
            .kw_import => {
                const ext = try self.parseWorldExtern(docs);
                return .{ .import = ext };
            },
            .kw_export => {
                const ext = try self.parseWorldExtern(docs);
                return .{ .@"export" = ext };
            },
            .kw_use => {
                const u = try self.parseUse();
                return .{ .use = u };
            },
            .kw_type => {
                const td = try self.parseTypeAlias(docs);
                return .{ .type = td };
            },
            .kw_record => return .{ .type = try self.parseRecord(docs) },
            .kw_variant => return .{ .type = try self.parseVariant(docs) },
            .kw_enum => return .{ .type = try self.parseEnum(docs) },
            .kw_flags => return .{ .type = try self.parseFlags(docs) },
            .kw_resource => return .{ .type = try self.parseResource(docs) },
            .kw_include => return .{ .include = try self.parseInclude(docs) },
            else => return self.failExpected(head, "`import`, `export`, `include`, `use`, a type or `}`"),
        }
    }

    fn parseWorldExtern(self: *Parser, docs: []const u8) ParseError!ast.WorldExtern {
        // After `import` / `export`, the head identifier can be:
        //   * `<id>: func(...) [-> T];`             — named func
        //   * `<id>: interface { ... }`             — inline interface
        //   * `<id>: <iface ref>;`                   — iface ref with a name
        //   * `<id>;`                                — in-package iface ref
        //   * `<id>@<semver>;`                       — versioned in-package
        //   * `<ns>:<name>/<iface>[@<semver>];`     — qualified iface ref
        //
        // Most of these start with `<id>:` so we have to peek
        // *past* the colon to disambiguate `<id>: func(...)` from
        // `<ns>:<name>/<iface>`.
        const head_text = try self.parseId();
        const peek = try self.peekNonDoc();

        switch (peek.tag) {
            .colon => {
                _ = try self.nextTok(); // consume `:`
                const after_colon = try self.nextNonDoc();
                if (after_colon.tag == .kw_func or after_colon.tag == .kw_async or try self.accessorAt(after_colon) != null) {
                    const f = try self.parseFunc(after_colon, false);
                    _ = try self.expect(.semicolon);
                    return .{ .named_func = .{ .docs = docs, .name = head_text, .func = f } };
                }
                switch (after_colon.tag) {
                    .kw_interface => {
                        _ = try self.expect(.lbrace);
                        var items = std.ArrayList(ast.InterfaceItem).empty;
                        while (true) {
                            const t = try self.nextNonDoc();
                            if (t.tag == .rbrace) break;
                            const it = try self.parseInterfaceItem(t);
                            try items.append(self.allocator, it);
                        }
                        // WIT has no `;` here, but older versions needed one.
                        _ = try self.eatIf(.semicolon);
                        return .{ .named_interface = .{ .docs = docs, .name = head_text, .items = try items.toOwnedSlice(self.allocator) } };
                    },
                    .id, .explicit_id => {
                        // `<ns>:<name>/<iface>[@<semver>]`. We've
                        // already consumed `<ns>:`; `after_colon` is
                        // `<name>`.
                        const name_text = try self.identText(after_colon, "a name");
                        var name: ?[]const u8 = null;
                        var ref: ast.InterfaceRef = .{ .name = name_text };
                        if (try self.eatIf(.slash)) {
                            ref = try self.parseInterfaceInPackage(head_text, name_text);
                        } else {
                            // `<id>: <iface>` or `<id>: <ns>:<name>/<iface>[@<semver>]`.
                            name = head_text;
                            if (try self.eatIf(.colon)) {
                                const package_name = try self.parseId();
                                _ = try self.expect(.slash);
                                ref = try self.parseInterfaceInPackage(name_text, package_name);
                            }
                        }
                        _ = try self.expect(.semicolon);
                        return .{ .interface_ref = .{ .docs = docs, .name = name, .ref = ref } };
                    },
                    else => return self.failExpected(after_colon, "`func`, `interface` or the name of an interface"),
                }
            },
            .at => {
                _ = try self.nextTok();
                _ = try self.parseSemverText();
                _ = try self.expect(.semicolon);
                return .{ .interface_ref = .{
                    .docs = docs,
                    .ref = .{ .name = head_text },
                } };
            },
            .semicolon => {
                _ = try self.nextTok();
                return .{ .interface_ref = .{
                    .docs = docs,
                    .ref = .{ .name = head_text },
                } };
            },
            else => return self.failExpected(peek, "`:` or `;`"),
        }
    }

    fn parseInclude(self: *Parser, docs: []const u8) ParseError!ast.Include {
        const ref = try self.parseInterfaceRef();
        if (!try self.eatIf(.kw_with)) {
            _ = try self.expect(.semicolon);
            return .{ .docs = docs, .target = ref };
        }
        _ = try self.expect(.lbrace);
        var with = std.ArrayList(ast.UseName).empty;
        while (true) {
            const t = try self.nextNonDoc();
            if (t.tag == .rbrace) break;
            const n = try self.identText(t, "a name or `}`");
            _ = try self.expect(.kw_as);
            try with.append(self.allocator, .{ .name = n, .rename = try self.parseId() });
            if (try self.isLastInBraces()) break;
        }
        // WIT has no `;` here, but older versions needed one.
        _ = try self.eatIf(.semicolon);
        return .{ .docs = docs, .target = ref, .with = try with.toOwnedSlice(self.allocator) };
    }

    fn parseId(self: *Parser) ParseError![]const u8 {
        return self.identText(try self.nextNonDoc(), "a name");
    }

    fn identText(self: *Parser, t: lexer.Tok, expected: []const u8) ParseError![]const u8 {
        const text = t.span.slice(self.source);
        switch (t.tag) {
            .id => return text,
            // Strip leading `%`.
            .explicit_id => return text[1..],
            .eof => return self.failExpected(t, expected),
            else => {
                if (!std.ascii.isAlphabetic(text[0])) return self.failExpected(t, expected);
                return self.failTok(t, "expected {s}, found the keyword `{s}`; as a name, write `%{s}`", .{ expected, text, text });
            },
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// Test helper: parses into an arena owned by the caller. Caller
/// must keep the arena alive while reading the returned document.
fn parseInto(arena: *std.heap.ArenaAllocator, source: []const u8) !ast.Document {
    var diag: ParseDiagnostic = .{};
    return parse(arena.allocator(), source, &diag) catch |err| {
        const tok_name: []const u8 = if (diag.token) |t| @tagName(t) else "?";
        std.debug.print(
            "parse error: {s} at '{s}' (token: .{s}): {s}\n",
            .{ @errorName(err), diag.at, tok_name, diag.msg },
        );
        return err;
    };
}

test "parse #192: leading doc comment before package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Before #192 was fixed, the leading-doc skip loop in
    // parseDocument used `nextNonDoc()` and silently ate the
    // `package` keyword along with the doc, so this source failed
    // with `error.UnexpectedToken` on the `wasi` identifier.
    const source =
        \\/// Doc comment before package.
        \\package docs:adder@0.1.0;
        \\
        \\interface i {
        \\    f: func();
        \\}
        \\
        \\world w {
        \\    import i;
        \\}
    ;
    const doc = try parseInto(&arena, source);
    try testing.expect(doc.package != null);
    try testing.expectEqualStrings("docs", doc.package.?.namespace);
    try testing.expectEqualStrings("adder", doc.package.?.name);
    try testing.expectEqualStrings("0.1.0", doc.package.?.version.?);
    try testing.expectEqual(@as(usize, 2), doc.items.len);
    try testing.expect(doc.items[0] == .interface);
    try testing.expectEqualStrings("i", doc.items[0].interface.name);
    // The leading doc was meant for the package decl (which has no
    // doc field); ensure it didn't leak onto the first interface.
    try testing.expectEqualStrings("", doc.items[0].interface.docs);
    try testing.expect(doc.items[1] == .world);
    try testing.expectEqualStrings("w", doc.items[1].world.name);
}

test "parse #192: leading doc comment with no package attaches to first item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // When there is no `package` decl, the leading doc should
    // attach to the first item as its docstring — matching the
    // normal "docs before any item" behaviour.
    const source =
        \\/// doc-for-iface
        \\interface foo {
        \\    bar: func();
        \\}
    ;
    const doc = try parseInto(&arena, source);
    try testing.expectEqual(@as(?ast.PackageId, null), doc.package);
    try testing.expectEqual(@as(usize, 1), doc.items.len);
    try testing.expect(doc.items[0] == .interface);
    try testing.expectEqualStrings("foo", doc.items[0].interface.name);
    try testing.expectEqualStrings("/// doc-for-iface", doc.items[0].interface.docs);
}

test "parse: empty document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena, "");
    try testing.expectEqual(@as(?ast.PackageId, null), doc.package);
    try testing.expectEqual(@as(usize, 0), doc.items.len);
}

test "parse: package decl only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena, "package docs:adder@0.1.0;");
    try testing.expect(doc.package != null);
    try testing.expectEqualStrings("docs", doc.package.?.namespace);
    try testing.expectEqualStrings("adder", doc.package.?.name);
    try testing.expectEqualStrings("0.1.0", doc.package.?.version.?);
}

test "parse: wamr adder example" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source =
        \\package docs:adder@0.1.0;
        \\
        \\interface add {
        \\    add: func(x: u32, y: u32) -> u32;
        \\}
        \\
        \\world adder {
        \\    export add;
        \\}
    ;
    const doc = try parseInto(&arena, source);
    try testing.expectEqual(@as(usize, 2), doc.items.len);

    try testing.expect(doc.items[0] == .interface);
    const iface = doc.items[0].interface;
    try testing.expectEqualStrings("add", iface.name);
    try testing.expectEqual(@as(usize, 1), iface.items.len);
    try testing.expect(iface.items[0] == .func);
    const func = iface.items[0].func;
    try testing.expectEqualStrings("add", func.name);
    try testing.expectEqual(@as(usize, 2), func.func.params.len);
    try testing.expectEqualStrings("x", func.func.params[0].name);
    try testing.expect(func.func.params[0].type == .u32);
    try testing.expect(func.func.result.? == .u32);

    try testing.expect(doc.items[1] == .world);
    const world = doc.items[1].world;
    try testing.expectEqualStrings("adder", world.name);
    try testing.expectEqual(@as(usize, 1), world.items.len);
    try testing.expect(world.items[0] == .@"export");
}

test "parse: wamr calculator-cmd example" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source =
        \\package docs:zigcalc@0.1.0;
        \\
        \\/// World for the Zig calculator.
        \\world app {
        \\    import docs:adder/add@0.1.0;
        \\}
    ;
    const doc = try parseInto(&arena, source);
    try testing.expect(doc.package != null);
    try testing.expectEqual(@as(usize, 1), doc.items.len);
    try testing.expect(doc.items[0] == .world);
    const w = doc.items[0].world;
    try testing.expectEqualStrings("app", w.name);
    try testing.expect(std.mem.startsWith(u8, w.docs, "///"));
    try testing.expectEqual(@as(usize, 1), w.items.len);
    try testing.expect(w.items[0] == .import);
    const imp = w.items[0].import;
    try testing.expect(imp == .interface_ref);
    const ref = imp.interface_ref.ref;
    try testing.expect(ref.package != null);
    try testing.expectEqualStrings("docs", ref.package.?.namespace);
    try testing.expectEqualStrings("adder", ref.package.?.name);
    try testing.expectEqualStrings("0.1.0", ref.package.?.version.?);
    try testing.expectEqualStrings("add", ref.name);
}

test "parse: record type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    record point {
        \\        x: s32,
        \\        y: s32,
        \\    }
        \\}
    );
    try testing.expectEqual(@as(usize, 1), doc.items.len);
    const iface = doc.items[0].interface;
    try testing.expectEqual(@as(usize, 1), iface.items.len);
    try testing.expect(iface.items[0] == .type);
    const td = iface.items[0].type;
    try testing.expectEqualStrings("point", td.name);
    try testing.expect(td.kind == .record);
    try testing.expectEqual(@as(usize, 2), td.kind.record.len);
    try testing.expectEqualStrings("x", td.kind.record[0].name);
    try testing.expect(td.kind.record[0].type == .s32);
}

test "parse: variant with payloads" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    variant shape {
        \\        circle(f64),
        \\        square,
        \\        triangle(tuple<f64, f64>),
        \\    }
        \\}
    );
    const td = doc.items[0].interface.items[0].type;
    try testing.expect(td.kind == .variant);
    try testing.expectEqual(@as(usize, 3), td.kind.variant.len);
    try testing.expectEqualStrings("circle", td.kind.variant[0].name);
    try testing.expect(td.kind.variant[0].type.? == .f64);
    try testing.expect(td.kind.variant[1].type == null);
    try testing.expect(td.kind.variant[2].type.? == .tuple);
}

test "parse: enum and flags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    enum direction { north, south, east, west }
        \\    flags perms { read, write, exec }
        \\}
    );
    const items = doc.items[0].interface.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expect(items[0].type.kind == .@"enum");
    try testing.expectEqual(@as(usize, 4), items[0].type.kind.@"enum".len);
    try testing.expect(items[1].type.kind == .flags);
    try testing.expectEqual(@as(usize, 3), items[1].type.kind.flags.len);
}

test "parse: list / option / result types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    take: func(xs: list<u8>, name: option<string>) -> result<u32, string>;
        \\}
    );
    const f = doc.items[0].interface.items[0].func.func;
    try testing.expect(f.params[0].type == .list);
    try testing.expect(f.params[0].type.list.* == .u8);
    try testing.expect(f.params[1].type == .option);
    try testing.expect(f.params[1].type.option.* == .string);
    try testing.expect(f.result.? == .result);
    try testing.expect(f.result.?.result.ok.?.* == .u32);
    try testing.expect(f.result.?.result.err.?.* == .string);
}

test "parse: type alias" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    type byte = u8;
        \\}
    );
    const td = doc.items[0].interface.items[0].type;
    try testing.expect(td.kind == .alias);
    try testing.expect(td.kind.alias == .u8);
}

test "parse: use clause with rename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    use other.{a, b as renamed};
        \\}
    );
    const u = doc.items[0].interface.items[0].use;
    try testing.expectEqualStrings("other", u.from.name);
    try testing.expectEqual(@as(usize, 2), u.names.len);
    try testing.expectEqualStrings("a", u.names[0].name);
    try testing.expectEqual(@as(?[]const u8, null), u.names[0].rename);
    try testing.expectEqualStrings("renamed", u.names[1].rename.?);
}

test "parse: explicit-id keyword as name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    %record: func();
        \\}
    );
    const f = doc.items[0].interface.items[0].func;
    try testing.expectEqualStrings("record", f.name);
}

test "parse: empty resource decl" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    resource file { }
        \\}
    );
    const td = doc.items[0].interface.items[0].type;
    try testing.expectEqualStrings("file", td.name);
    try testing.expectEqual(@as(usize, 0), td.kind.resource.len);
}

test "parse: resource with method, static, constructor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    resource output-stream {
        \\        constructor(seed: u32);
        \\        blocking-write-and-flush: func(contents: list<u8>) -> result;
        \\        check-write: static func() -> u64;
        \\    }
        \\}
    );
    const methods = doc.items[0].interface.items[0].type.kind.resource;
    try testing.expectEqual(@as(usize, 3), methods.len);
    try testing.expectEqual(ast.ResourceMethodKind.constructor, methods[0].kind);
    try testing.expectEqual(@as(usize, 1), methods[0].func.params.len);
    try testing.expectEqual(ast.ResourceMethodKind.method, methods[1].kind);
    try testing.expectEqualStrings("blocking-write-and-flush", methods[1].name);
    try testing.expectEqual(ast.ResourceMethodKind.static, methods[2].kind);
    try testing.expectEqualStrings("check-write", methods[2].name);
}

test "parse #261: async func, future, stream, error-context (P3)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    run: async func() -> result;
        \\    read: func() -> tuple<stream<u8>, future<result<_, u32>>>;
        \\    bare: func() -> future;
        \\    ec: func() -> error-context;
        \\}
    );
    const items = doc.items[0].interface.items;

    // `async func` sets is_async; a plain func does not.
    try testing.expect(items[0].func.func.is_async);
    try testing.expect(!items[1].func.func.is_async);

    // tuple<stream<u8>, future<result<_, u32>>>
    const read_res = items[1].func.func.result.?;
    try testing.expect(read_res == .tuple);
    try testing.expect(read_res.tuple[0] == .stream);
    try testing.expect(read_res.tuple[0].stream.?.* == .u8);
    try testing.expect(read_res.tuple[1] == .future);
    try testing.expect(read_res.tuple[1].future.?.* == .result);

    // Bare `future` (no payload).
    const bare_res = items[2].func.func.result.?;
    try testing.expect(bare_res == .future);
    try testing.expect(bare_res.future == null);

    // `error-context`.
    try testing.expect(items[3].func.func.result.? == .error_context);
}

test "parse #261: async resource method (P3)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    resource r {
        \\        m: async func() -> result;
        \\        s: static async func(data: stream<u8>) -> future<result>;
        \\        plain: func();
        \\    }
        \\}
    );
    const methods = doc.items[0].interface.items[0].type.kind.resource;
    try testing.expectEqual(ast.ResourceMethodKind.method, methods[0].kind);
    try testing.expect(methods[0].func.is_async);
    try testing.expectEqual(ast.ResourceMethodKind.static, methods[1].kind);
    try testing.expect(methods[1].func.is_async);
    try testing.expect(!methods[2].func.is_async);
}

test "parse: borrow<R> and own<R> type syntax" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    drop-it: func(s: own<output-stream>);
        \\    write: func(s: borrow<output-stream>, data: list<u8>);
        \\}
    );
    const items = doc.items[0].interface.items;
    const own_ty = items[0].func.func.params[0].type;
    const borrow_ty = items[1].func.func.params[0].type;
    try testing.expect(own_ty == .own);
    try testing.expectEqualStrings("output-stream", own_ty.own);
    try testing.expect(borrow_ty == .borrow);
    try testing.expectEqualStrings("output-stream", borrow_ty.borrow);
}

test "parse #195: @since/@unstable/@deprecated annotations at item positions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Annotations attach (per the canonical wasi-http layout) to
    // every item-introducing keyword: world, interface, use,
    // import/export, include, type aliases, record/variant/enum/
    // flags, resource decls, resource members (constructor/method/
    // static), and individual named funcs. The parser drops them
    // as no-op metadata.
    const source =
        \\package docs:demo@0.2.6;
        \\
        \\@since(version = 0.2.0)
        \\interface i {
        \\    @since(version = 0.2.0)
        \\    use other.{thing};
        \\
        \\    @since(version = 0.2.0)
        \\    type byte = u8;
        \\
        \\    @since(version = 0.2.0)
        \\    record r { x: u32 }
        \\
        \\    @since(version = 0.2.0)
        \\    variant v { a, b(string) }
        \\
        \\    @since(version = 0.2.0)
        \\    enum e { a, b }
        \\
        \\    @since(version = 0.2.0)
        \\    flags f { a, b }
        \\
        \\    @unstable(feature = experimental)
        \\    resource res {
        \\        @since(version = 0.2.0)
        \\        constructor();
        \\        @since(version = 0.2.0)
        \\        m: func();
        \\        @since(version = 0.2.0)
        \\        s: static func();
        \\    }
        \\
        \\    @since(version = 0.2.0)
        \\    bare-func: func();
        \\}
        \\
        \\@deprecated
        \\world w {
        \\    @since(version = 0.2.0)
        \\    import i;
        \\    @since(version = 0.2.0)
        \\    export i;
        \\    @since(version = 0.2.0)
        \\    include base;
        \\}
        \\
        \\world base {
        \\    import i;
        \\}
    ;
    const doc = try parseInto(&arena, source);
    try testing.expect(doc.package != null);
    try testing.expectEqual(@as(usize, 3), doc.items.len);
    try testing.expect(doc.items[0] == .interface);
    // Verify the interface's items parsed through annotations: use,
    // type, record, variant, enum, flags, res (resource), bare-func.
    const iface_items = doc.items[0].interface.items;
    try testing.expectEqual(@as(usize, 8), iface_items.len);
    try testing.expect(iface_items[0] == .use);
    try testing.expect(iface_items[1] == .type);
    try testing.expect(iface_items[2] == .type);
    try testing.expect(iface_items[3] == .type);
    try testing.expect(iface_items[4] == .type);
    try testing.expect(iface_items[5] == .type);
    try testing.expect(iface_items[6] == .type);
    try testing.expect(iface_items[7] == .func);
    // World w has 3 items: import + export + include.
    try testing.expect(doc.items[1] == .world);
    try testing.expectEqual(@as(usize, 3), doc.items[1].world.items.len);
}

test "parse #195: trailing comma in single-line func param list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\interface i {
        \\    f: func(x: u32,) -> u32;
        \\}
    );
    const items = doc.items[0].interface.items;
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expect(items[0] == .func);
    try testing.expectEqual(@as(usize, 1), items[0].func.func.params.len);
    try testing.expectEqualStrings("x", items[0].func.func.params[0].name);
}

test "parse #195: trailing comma in multi-line func param list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Mirrors the canonical wasi-* style: every multi-line func sig
    // has a trailing comma after the last param before `)`.
    const doc = try parseInto(&arena,
        \\interface i {
        \\    subscribe-instant: func(
        \\        when: u64,
        \\    ) -> u32;
        \\    blocking-read: func(
        \\        max: u64,
        \\        offset: u32,
        \\    );
        \\}
    );
    const items = doc.items[0].interface.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqual(@as(usize, 1), items[0].func.func.params.len);
    try testing.expectEqualStrings("when", items[0].func.func.params[0].name);
    try testing.expect(items[0].func.func.result.? == .u32);
    try testing.expectEqual(@as(usize, 2), items[1].func.func.params.len);
    try testing.expect(items[1].func.func.result == null);
}

test "parse #195: stacked annotations on a single item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\@since(version = 0.2.0)
        \\@unstable(feature = io)
        \\@deprecated
        \\interface foo {
        \\    bar: func();
        \\}
    );
    try testing.expectEqual(@as(usize, 1), doc.items.len);
    try testing.expect(doc.items[0] == .interface);
    try testing.expectEqualStrings("foo", doc.items[0].interface.name);
}

test "parse #195: bare annotation with no args" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\@unstable
        \\interface foo {
        \\    @deprecated
        \\    bar: func();
        \\}
    );
    try testing.expectEqual(@as(usize, 1), doc.items.len);
    try testing.expectEqualStrings("foo", doc.items[0].interface.name);
    try testing.expectEqual(@as(usize, 1), doc.items[0].interface.items.len);
}

test "parse #216: failure diagnostic carries the offending token tag" {
    // Issue #216 asks the parser to surface the actual token kind
    // that triggered an `UnexpectedToken` error, so users producing
    // smaller repros can pinpoint the construct. `failTok` plumbs
    // the tag into `ParseDiagnostic.token` for every error site.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source =
        \\interface foo {
        \\    bar: 123;
        \\}
    ;
    var diag: ParseDiagnostic = .{};
    try testing.expectError(error.UnexpectedToken, parse(arena.allocator(), source, &diag));
    try testing.expect(diag.token != null);
    // The `123` integer literal where a `func` keyword was expected
    // — exact tag depends on lexer enum values; assert by name.
    try testing.expectEqualStrings("integer", @tagName(diag.token.?));
}

test "parse #556: basic syntax" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseInto(&arena,
        \\package %use:%import@1.0.0;
        \\use c:d/e@2.0.0 as other;
        \\interface t {
        \\    f: func(
        \\        a: tuple<u8, u16,>,
        \\        b: map, /// A comment after the last parameter.
        \\    ) -> map<string, list<u32, 4>>;
        \\    type map = u32;
        \\}
        \\world w {
        \\    import a: interface { f: func(); }
        \\    import b: interface { f: func(); };
        \\    import c: t;
        \\    export d: c:d/e@2.0.0;
        \\    include v with { f as g }
        \\    include v with { f as h };
        \\    resource r;
        \\}
    );
    try testing.expectEqualStrings("use", doc.package.?.namespace);
    try testing.expectEqualStrings("import", doc.package.?.name);
    try testing.expectEqualStrings("other", doc.items[0].use.visibleName());
    try testing.expectEqualStrings("2.0.0", doc.items[0].use.from.package.?.version.?);

    const func = doc.items[1].interface.items[0].func.func;
    try testing.expectEqual(2, func.params[0].type.tuple.len);
    try testing.expectEqualStrings("map", func.params[1].type.name);
    try testing.expectEqual(.string, func.result.?.map.key.*);
    try testing.expectEqual(4, func.result.?.map.value.fixed_list.len);

    const items = doc.items[2].world.items;
    try testing.expectEqual(7, items.len);
    try testing.expectEqualStrings("b", items[1].import.named_interface.name);
    try testing.expectEqualStrings("c", items[2].import.interface_ref.name.?);
    try testing.expectEqualStrings("t", items[2].import.interface_ref.ref.name);
    try testing.expectEqualStrings("d", items[3].@"export".interface_ref.name.?);
    try testing.expectEqualStrings("c", items[3].@"export".interface_ref.ref.package.?.namespace);
    try testing.expectEqualStrings("h", items[5].include.with[0].rename.?);
    try testing.expectEqualStrings("r", items[6].type.name);
}

test "parse: a `use` is only for its file or nested package" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try parseFiles(arena.allocator(), &.{
        .{ .path = "a.wit", .text =
        \\package a:b;
        \\interface i { use types.{t}; }
        \\world w { import types; import types: types; export x: interface { use types.{t}; } use types.{t}; include types; }
        \\use x:y/types;
        },
        .{ .path = "b.wit", .text =
        \\interface types { type t = u32; }
        \\interface j { use types.{t}; use q.{u}; }
        \\use local as q;
        },
        .{ .path = "c.wit", .text = "package n:n { use x:z/types; interface k { use types.{t}; } } package n:m { interface l { use types.{t}; } }" },
    }, null);

    const world = doc.items[1].world.items;
    for ([_]ast.InterfaceRef{
        doc.items[0].interface.items[0].use.from,
        world[0].import.interface_ref.ref,
        world[1].import.interface_ref.ref,
        world[2].@"export".named_interface.items[0].use.from,
        world[3].use.from,
        world[4].include.target,
        doc.items[4].interface.items[0].use.from,
        doc.items[4].interface.items[1].use.from,
        doc.nested[0].items[1].interface.items[0].use.from,
        doc.nested[1].items[0].interface.items[0].use.from,
    }, [_][2]?[]const u8{
        .{ "y", "types" },
        .{ "y", "types" },
        .{ "y", "types" },
        .{ "y", "types" },
        .{ "y", "types" },
        // A `use` is only for interfaces.
        .{ null, "types" },
        .{ null, "types" },
        .{ null, "local" },
        .{ "z", "types" },
        .{ null, "types" },
    }) |ref, expected| {
        try testing.expectEqualStrings(expected[1].?, ref.name);
        if (expected[0]) |package| try testing.expectEqualStrings(package, ref.package.?.name) else try testing.expectEqual(null, ref.package);
    }
}

test "parse #556: types that WIT does not have" {
    for ([_][]const u8{
        "interface t { type a = map<f32, u8>; }",
        "interface t { type a = list<u8, 0>; }",
        "interface t { type a = tuple<,>; }",
        "interface t { resource r { constructor() -> r; } }",
        "interface t { resource r { constructor() -> result<u32>; } }",
    }) |source| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try testing.expectError(error.UnexpectedToken, parse(arena.allocator(), source, null));
    }
}

test "parse #513: messages for wrong syntax" {
    const eof = "found the end of the file";
    for ([_]struct { []const u8, []const u8 }{
        .{ "export f: func( -> s32;", "1:1: expected `interface`, `world`, `use` or `package`, found `export`" },
        .{ "world w {\n  export f: func( -> s32;\n}", "2:19: expected the name of a parameter or `)`, found `->`" },
        .{ "world w {\r\n  import f: func()\r\n}", "3:1: expected `;`, found `}`" },
        .{ "world w { import a; ", "1:21: expected `import`, `export`, `include`, `use`, a type or `}`, " ++ eof },
        .{ "world w { import a b; }", "1:20: expected `:` or `;`, found `b`" },
        .{ "world w { import a: { } }", "1:21: expected `func`, `interface` or the name of an interface, found `{`" },
        .{ "package a:b", "1:12: expected `;`, " ++ eof },
        .{ "package a:b { interface i { } ", "1:31: expected `}`, " ++ eof },
        .{ "interface i { type a = ; }", "1:24: expected a type, found `;`" },
        .{ "interface i { type a = list<u8, x>; }", "1:33: expected a number, found `x`" },
        .{ "interface i { type a = list<u8, 0>; }", "1:33: the length of a list has to be from 1 to 4294967295" },
        .{ "interface i { type a = stream<char>; }", "1:31: a `stream` cannot have the type `char`" },
        .{ "interface i { record type { a: u8 } }", "1:22: expected a name, found the keyword `type`; as a name, write `%type`" },
        .{ "interface i { resource r { a: u8; } }", "1:31: expected `func`, found `u8`" },
        .{ "interface i { a: async get() -> u8; }", "1:24: expected `func`, found `get`" },
        .{ "world w { import a: %get() -> u8; }", "1:25: expected `;`, found `(`" },
        .{ "world w { import a: get(); }", "1:21: a getter has to return a value" },
        .{ "world w { import a: get(b: u8) -> u8; }", "1:25: a getter cannot have parameters" },
        .{ "world w { import a: get() -> result<_, u8>; }", "1:30: a `result` that a getter returns needs a type for its value" },
        .{ "interface i { resource r { a: static set(); } }", "1:38: a setter needs a parameter" },
        .{ "interface i { a: set(b: u8, c: u8); }", "1:29: a setter can only have one parameter" },
        .{ "interface i { a: set(b: u8) -> u8; }", "1:32: a setter can only return nothing, or a `result` without a type for its value" },
        .{ "interface i { a: set(b: u8) -> result<u8>; }", "1:32: a setter can only return nothing, or a `result` without a type for its value" },
        .{ "interface i { stream; }", "1:15: expected a function, a type, `use` or `}`, found `stream`" },
        .{ "@external-id(\"a\") interface i { }", "1:2: the annotation `@external-id` is not supported" },
        .{ "@since(version = 1.0.0 interface i { }", "1:39: expected `)`, " ++ eof },
        .{ "interface i {\n  /* a /* b */\n}", "2:3: this comment has no end" },
        .{ "interface %1 { }", "1:12: expected a name after `%`" },
        .{ "interface $ { }", "1:11: unexpected character `$`" },
        .{ "// \u{fc}\ninterface \u{201c}i\u{201d} { }", "2:11: unexpected character U+201C" },
        .{ "\xff\xfei\x00", "1:1: expected UTF-8, found the byte 0xff" },
        .{ "interface a { } interface a { }", "1:27: there is more than one interface or world 'a'" },
        .{ "use x:y/a; interface a { }", "1:22: there is more than one interface or world 'a'" },
        .{ "interface c { } package x:y { interface i { } world i { } }", "1:53: there is more than one interface or world 'i'" },
        .{ "world w { include v with { a } }", "1:30: expected `as`, found `}`" },
        .{ "interface i { enum e { a b } }", "1:26: expected `,` or `}`, found `b`" },
    }) |case| {
        const text, const expected = case;
        errdefer std.debug.print("{s}\n", .{text});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const source = try resolver.combineWitSources(arena.allocator(), &.{
            .{ .path = "a.wit", .text = "package a:b;" },
            .{ .path = "b.wit", .text = text },
            .{ .path = "c.wit", .text = "interface c { }" },
        });
        var diag: ParseDiagnostic = .{};
        try testing.expect(std.meta.isError(parse(arena.allocator(), source, &diag)));
        const location = resolver.locate(source, diag.at).?;
        try testing.expectEqualStrings("b.wit", location.path);
        try testing.expectFmt(expected, "{d}:{d}: {s}", .{ location.line, location.column, diag.msg });
    }
}

test "parse #195: every canonical wasi-* WIT file parses individually" {
    // Phase 1 acceptance for #195: every `*.wit` file in canonical
    // wasi-http@0.2.6 + wasi-cli + wasi-io + wasi-clocks +
    // wasi-random + wasi-filesystem + wasi-sockets (all pinned at
    // v0.2.6) parses without grammar errors.
    //
    // Files vendored at src/component/wit/wasi-canon/<pkg>/*.wit. Some files
    // omit a `package` decl (it's inherited from sibling files in
    // the same directory in the canonical multi-file layout); this
    // test prepends a synthetic placeholder package decl when one
    // is missing, since standalone parse is what's exercised here
    // (multi-file primary-package handling is Phase 2 scope).
    const Fixture = struct { path: []const u8, content: []const u8 };
    var fixture_list: std.ArrayList(Fixture) = .empty;
    defer fixture_list.deinit(testing.allocator);
    for (wasi_canon.version_sets) |vs| {
        for (vs.packages) |pkg| {
            for (pkg.files) |file| {
                try fixture_list.append(testing.allocator, .{ .path = file.path, .content = file.content });
            }
        }
    }
    const fixtures = fixture_list.items;

    for (fixtures) |f| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const ar = arena.allocator();

        // Prepend a synthetic placeholder `package` decl when the
        // file doesn't carry one. The Phase 1 test only exercises
        // parser grammar coverage; multi-file primary-package
        // inheritance is Phase 2 scope.
        const trimmed = std.mem.trimStart(u8, f.content, " \t\r\n");
        // Skip leading line/doc comments to find the first real keyword.
        var i: usize = 0;
        while (i < trimmed.len) {
            if (std.mem.startsWith(u8, trimmed[i..], "///")) {
                while (i < trimmed.len and trimmed[i] != '\n') i += 1;
            } else if (std.mem.startsWith(u8, trimmed[i..], "//")) {
                while (i < trimmed.len and trimmed[i] != '\n') i += 1;
            } else if (std.mem.startsWith(u8, trimmed[i..], "/*")) {
                // skip block comment
                while (i + 1 < trimmed.len and !(trimmed[i] == '*' and trimmed[i + 1] == '/')) i += 1;
                if (i + 1 < trimmed.len) i += 2;
            } else if (trimmed[i] == ' ' or trimmed[i] == '\t' or trimmed[i] == '\r' or trimmed[i] == '\n') {
                i += 1;
            } else {
                break;
            }
        }
        const has_pkg = i < trimmed.len and std.mem.startsWith(u8, trimmed[i..], "package ");
        const src = if (has_pkg)
            f.content
        else
            try std.fmt.allocPrint(ar, "package wabt:test@0.2.6;\n{s}", .{f.content});

        var diag: ParseDiagnostic = .{};
        _ = parse(ar, src, &diag) catch |err| {
            const tok_name: []const u8 = if (diag.token) |t| @tagName(t) else "?";
            std.debug.print(
                "\nfile: {s}\nerror: {s} at '{s}' (token: .{s}): {s}\n",
                .{ f.path, @errorName(err), diag.at, tok_name, diag.msg },
            );
            return err;
        };
    }
}
