//! The debug information (DWARF) for the Zig code in an image or an object.
//!
//! `Dwarf` generates it together with the code, and in an incremental update, only for what changes. The
//! program itself does not need these sections. So what depends on the place of something waits for `flush`,
//! when nothing moves any more: addresses, offsets into other sections, and what fills unused space.
//!
//! That is also why the relocations are not in `Coff.relocs`. The loader would have to read the sections to
//! apply those, and a reference to an extern from here must not import it. An object gets its table of
//! relocations in `flush`, too.

dwarf: Dwarf,
sections: std.enums.EnumArray(Section, MappedFile.Node.Index),
/// `Node.debug_node` has the first relocation of each node.
relocs: std.ArrayList(Reloc),
/// Linked with `Reloc.next`.
free_relocs: Reloc.Index,
/// The first relocation of the nodes between `rewrite` and `commit`. If there is an error between them, the
/// old contents and relocations stay.
new_relocs: std.array_hash_map.Auto(MappedFile.Node.Index, Reloc.Index),
/// What `commit` got, until `writePending`.
pending: std.array_hash_map.Auto(MappedFile.Node.Index, []u8),
/// Debug information refers to externs with these symbols. `flush` gives them the address of the global
/// with the same name, if the program has one.
externs: std.array_hash_map.Auto(InternPool.Nav.Index, Symbol.Index),

pub const Section = enum {
    debug_abbrev,
    debug_addr,
    debug_info,
    debug_line,
    debug_line_str,
    debug_rnglists,
    debug_str,
    debug_str_offsets,

    fn name(section: Section) []const u8 {
        return switch (section) {
            inline else => |tag| "." ++ @tagName(tag),
        };
    }

    /// Whether the section consists of units, so that unused space in it has to be one, too.
    fn hasUnits(section: Section) bool {
        return switch (section) {
            .debug_addr, .debug_info, .debug_line, .debug_rnglists, .debug_str_offsets => true,
            .debug_abbrev, .debug_line_str, .debug_str => false,
        };
    }
};

pub const Reloc = struct {
    /// Where to write, relative to the start of the node.
    offset: u32,
    /// The next relocation in the same node.
    next: Reloc.Index,
    target: Target,
    addend: u64,

    pub const Index = enum(u32) {
        none = std.math.maxInt(u32),
        _,

        fn get(ri: Reloc.Index, debug: *Debug) *Reloc {
            return &debug.relocs.items[@backingInt(ri)];
        }
    };

    const Target = union(enum) {
        /// The offset of a node in its section.
        node: MappedFile.Node.Index,
        /// An address, or the offset of a thread-local variable.
        symbol: Symbol.Index,
    };
};

pub fn deinit(debug: *Debug, gpa: std.mem.Allocator) void {
    debug.dwarf.deinit();
    debug.relocs.deinit(gpa);
    debug.new_relocs.deinit(gpa);
    for (debug.pending.values()) |contents| gpa.free(contents);
    debug.pending.deinit(gpa);
    debug.externs.deinit(gpa);
    debug.* = undefined;
}

/// Adds the sections if the output gets debug information.
pub fn prelink(coff: *Coff) Error!void {
    const comp = coff.base.comp;
    const gpa = comp.gpa;
    if (comp.zcu == null or comp.config.use_llvm) return;
    // Objects for other CPUs only have data, see `Config.resolve`.
    if (coff.targetLoad(&coff.headerPtr().machine) != .AMD64) return;
    const format = switch (comp.config.debug_format) {
        .dwarf => |format| format,
        .strip, .code_view => return,
    };
    coff.debug = .{
        .dwarf = .init(&coff.base, format),
        .sections = undefined,
        .relocs = .empty,
        .free_relocs = .none,
        .new_relocs = .empty,
        .pending = .empty,
        .externs = .empty,
    };
    const debug = &coff.debug.?;

    for (std.enums.values(Section)) |section| {
        const ni = try addSection(coff, try coff.getOrPutString(section.name()));
        debug.sections.set(section, ni);
        if (!section.hasUnits()) continue;
        // If nothing else is at the start of the section, there is always space for this.
        const padding_ni = try addNode(coff, ni, .only_header, .{});
        var nw: MappedFile.Node.Writer = undefined;
        padding_ni.writer(gpa, &coff.mf, &nw);
        defer nw.deinit();
        (switch (section) {
            .debug_info => debug.dwarf.genDebugInfoUnitPadding(&nw.interface),
            else => debug.dwarf.genUnitPadding(&nw.interface),
        }) catch return nw.err.?;
    }

    const dwarf = &debug.dwarf;
    // Unused space refers to the table at the start of the section, see `Dwarf.genDebugInfoUnitPadding`.
    dwarf.debug_abbrev.ni = .wrap(try addNode(coff, debug.sections.get(.debug_abbrev), .only_header, .{}));
    dwarf.debug_line_str.ni = .wrap(try addNode(coff, debug.sections.get(.debug_line_str), .floating, .{}));
    dwarf.debug_str.ni = .wrap(try addNode(coff, debug.sections.get(.debug_str), .floating, .{}));
    const debug_addr_ni = try addNode(coff, debug.sections.get(.debug_addr), .floating, .{
        .alignment = .fromByteUnits(@backingInt(dwarf.address_size)),
    });
    dwarf.debug_addr.ni = .wrap(debug_addr_ni);
    {
        var nw: MappedFile.Node.Writer = undefined;
        debug_addr_ni.writer(gpa, &coff.mf, &nw);
        defer nw.deinit();
        dwarf.genDebugAddrHeader(&nw.interface) catch return nw.err.?;
    }
    const debug_str_offsets_ni = try addNode(coff, debug.sections.get(.debug_str_offsets), .floating, .{
        .alignment = .fromByteUnits(dwarf.secOffsetSize()),
    });
    dwarf.debug_str_offsets.ni = .wrap(debug_str_offsets_ni);
    {
        var nw: MappedFile.Node.Writer = undefined;
        debug_str_offsets_ni.writer(gpa, &coff.mf, &nw);
        defer nw.deinit();
        dwarf.genDebugStrOffsetsHeader(&nw.interface) catch return nw.err.?;
    }
}

/// Adds a section for debug information. The program does not need it.
pub fn addSection(coff: *Coff, name: Coff.String) Error!MappedFile.Node.Index {
    const gpa = coff.base.comp.gpa;
    const mf = &coff.mf;
    const si = try coff.addSection(name, .{
        .CNT_INITIALIZED_DATA = true,
        // In an image, the parts from different objects must directly follow each other.
        .ALIGN = if (coff.isImage()) .NONE else .@"1BYTES",
        .MEM_DISCARDABLE = true,
        .MEM_READ = true,
    });
    coff.nodes.set(@backingInt(si.node(coff)), .{ .debug_section = si });

    const header = coff.headerPtr();
    var flags = coff.targetLoad(&header.flags);
    flags.DEBUG_STRIPPED = false;
    coff.targetStore(&header.flags, flags);
    if (!coff.isImage()) return si.node(coff);

    // The name does not fit into the header of the section, so that refers to a string table. It follows
    // the symbol table, which is empty.
    const table_ni = coff.image_string_table_ni.unwrap() orelse table_ni: {
        try coff.nodes.ensureUnusedCapacity(gpa, 1);
        const table_ni = try Node.known.header.addHeaderChildAfter(gpa, mf, .wrap(Node.known.section_table), .{
            .size = @sizeOf(u32),
            .moved = true,
        });
        coff.nodes.appendAssumeCapacity(.image_string_table);
        coff.image_string_table_ni = .wrap(table_ni);
        break :table_ni table_ni;
    };
    _, const offset = table_ni.location(mf).resolve(mf);
    const name_slice = name.toSlice(coff);
    try table_ni.resizeLeaf(gpa, mf, offset + name_slice.len + 1);
    const table = table_ni.slice(mf);
    std.mem.writeInt(u32, table[0..4], @intCast(table.len), coff.targetEndian());
    @memcpy(table[@intCast(offset)..], name_slice[0 .. name_slice.len + 1]);

    const header_name = &si.get(coff).section_number.header(coff).name;
    @memset(header_name, 0);
    _ = std.mem.print(header_name, "/{d}", .{offset}) catch unreachable;
    return si.node(coff);
}

/// The section with this name, if a part of it is from here.
pub fn sectionByName(name: []const u8) ?Section {
    return for (std.enums.values(Section)) |section| {
        if (std.mem.eql(u8, section.name(), name)) break section;
    } else null;
}

pub fn addNode(
    coff: *Coff,
    parent_ni: MappedFile.Node.Index,
    position: enum { floating, only_header, only_footer },
    opts: MappedFile.Node.AddOptions,
) Error!MappedFile.Node.Index {
    const gpa = coff.base.comp.gpa;
    try coff.nodes.ensureUnusedCapacity(gpa, 1);
    const ni = try switch (position) {
        .floating => parent_ni.addFloatingChild(gpa, &coff.mf, opts),
        .only_header => parent_ni.addOnlyHeaderChild(gpa, &coff.mf, opts),
        .only_footer => parent_ni.addOnlyFooterChild(gpa, &coff.mf, opts),
    };
    coff.nodes.appendAssumeCapacity(.{ .debug_node = .none });
    return ni;
}

/// Adds a node for an entry in `.debug_info`.
pub fn addEntry(coff: *Coff, unit: *Dwarf.Unit) link.Error!MappedFile.Node.Index {
    return addNode(coff, unit.debug_info_ni.unwrap().?, .floating, .{}) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return failWrite(coff),
    };
}

/// Prepares to replace the contents and the relocations of a node. `commit` completes that.
pub fn rewrite(
    coff: *Coff,
    ni: MappedFile.Node.Index,
    nw: *MappedFile.Node.Writer,
) std.mem.Allocator.Error!void {
    const debug = &coff.debug.?;
    const gop = try debug.new_relocs.getOrPut(coff.base.comp.gpa, ni);
    if (gop.found_existing) debug.freeRelocs(gop.value_ptr.*); // from before an error
    gop.value_ptr.* = .none;
    ni.bufferedWriter(coff.base.comp.gpa, &coff.mf, nw);
}

pub fn commit(coff: *Coff, nw: *MappedFile.Node.Writer) std.mem.Allocator.Error!void {
    const gpa = coff.base.comp.gpa;
    const debug = &coff.debug.?;
    try debug.pending.ensureUnusedCapacity(gpa, 1);
    const contents = try nw.toOwnedSlice();
    const gop = debug.pending.getOrPutAssumeCapacity(nw.ni);
    if (gop.found_existing) gpa.free(gop.value_ptr.*);
    gop.value_ptr.* = contents;

    debug.freeRelocs(coff.getNode(nw.ni).debug_node);
    coff.nodes.set(@backingInt(nw.ni), .{ .debug_node = debug.new_relocs.fetchSwapRemove(nw.ni).?.value });
}

fn freeRelocs(debug: *Debug, first_ri: Reloc.Index) void {
    if (first_ri == .none) return;
    var last_ri = first_ri;
    while (last_ri.get(debug).next != .none) last_ri = last_ri.get(debug).next;
    last_ri.get(debug).next = debug.free_relocs;
    debug.free_relocs = first_ri;
}

/// Writes the new contents of all nodes. At once, because units that grow in turns have to move again and
/// again, and leave unused space behind each time.
fn writePending(debug: *Debug, coff: *Coff) Error!void {
    const gpa = coff.base.comp.gpa;
    const mf = &coff.mf;
    var unit_sizes: std.array_hash_map.Auto(MappedFile.Node.Index, u64) = .empty;
    defer unit_sizes.deinit(gpa);
    for (debug.pending.keys(), debug.pending.values()) |ni, contents| {
        const gop = try unit_sizes.getOrPutValue(gpa, ni.parent(mf).unwrap().?, 0);
        gop.value_ptr.* += contents.len;
    }
    for (unit_sizes.keys(), unit_sizes.values()) |unit_ni, size| {
        _, const old_size = unit_ni.location(mf).resolve(mf);
        if (size > old_size)
            try unit_ni.growExact(gpa, mf, unit_ni.alignment(mf).forward(old_size + size));
    }
    while (debug.pending.pop()) |entry| {
        defer gpa.free(entry.value);
        try entry.key.resizeLeaf(gpa, mf, entry.value.len);
        @memcpy(entry.key.slice(mf), entry.value);
    }
}

pub fn addReloc(
    coff: *Coff,
    ni: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: u64,
) link.Error!void {
    const debug = &coff.debug.?;
    const ri = switch (debug.free_relocs) {
        .none => ri: {
            const ri: Reloc.Index = @fromBackingInt(@intCast(debug.relocs.items.len));
            _ = try debug.relocs.addOne(coff.base.comp.gpa);
            break :ri ri;
        },
        else => |ri| ri: {
            debug.free_relocs = ri.get(debug).next;
            break :ri ri;
        },
    };
    const new_first_ri = debug.new_relocs.getPtr(ni);
    ri.get(debug).* = .{
        .offset = @intCast(offset),
        .next = if (new_first_ri) |first_ri| first_ri.* else coff.getNode(ni).debug_node,
        .target = target,
        .addend = addend,
    };
    if (new_first_ri) |first_ri| first_ri.* = ri else coff.nodes.set(@backingInt(ni), .{ .debug_node = ri });
}

/// Elsewhere in `Coff`, an atom is a symbol.
const Atom = packed struct(u32) { index: u31, is_debug_node: bool };

pub fn atomId(ni: MappedFile.Node.Index) link.File.AtomId {
    const atom: Atom = .{ .index = @intCast(@backingInt(ni)), .is_debug_node = true };
    return @fromBackingInt(@as(u32, @bitCast(atom)));
}

pub fn nodeOfAtom(atom_id: link.File.AtomId) ?MappedFile.Node.Index {
    const atom: Atom = @bitCast(@backingInt(atom_id));
    return if (atom.is_debug_node) @fromBackingInt(@as(u32, atom.index)) else null;
}

/// The symbol for a reference from the debug information.
pub fn navSymbol(coff: *Coff, nav_index: InternPool.Nav.Index) link.Error!link.File.SymbolId {
    const gpa = coff.base.comp.gpa;
    const ip = &coff.base.comp.zcu.?.intern_pool;
    if (ip.getNav(nav_index).getExtern(ip) == null) return coff.navSymbol(nav_index);
    try coff.symbols.ensureUnusedCapacity(gpa, 1);
    const gop = try coff.debug.?.externs.getOrPut(gpa, nav_index);
    if (!gop.found_existing) gop.value_ptr.* = coff.addSymbolAssumeCapacity();
    return @bitCast(gop.value_ptr.*);
}

pub fn zcuFilesReady(debug: *Debug, coff: *Coff) Error!void {
    const zcu = coff.base.comp.zcu.?;
    const gpa = zcu.gpa;
    const dwarf = &debug.dwarf;
    if (!try dwarf.updateUnits(zcu)) return;
    for (dwarf.units) |*unit| {
        if (!unit.alive) continue;
        const opts: MappedFile.Node.AddOptions = .{ .alignment = coff.mf.flags.block_size };
        if (unit.debug_info_ni == .none) {
            const ni = try addNode(coff, debug.sections.get(.debug_info), .floating, opts);
            unit.debug_info_ni = .wrap(ni);
            unit.debug_info_header_ni = .wrap(try addNode(coff, ni, .only_header, .{}));
            // Space for what ends the unit, see `finishUnit`.
            unit.debug_info_footer_ni = .wrap(try addNode(coff, ni, .only_footer, .{
                .size = comptime Dwarf.uleb128Size(@backingInt(Dwarf.AbbrevCode.null)) * 2,
            }));
        }
        if (unit.debug_line_ni == .none) {
            const ni = try addNode(coff, debug.sections.get(.debug_line), .floating, opts);
            unit.debug_line_ni = .wrap(ni);
            unit.debug_line_header_ni = .wrap(try addNode(coff, ni, .only_header, .{}));
        }
        if (unit.debug_rnglists_ni == .none) {
            const ni = try addNode(coff, debug.sections.get(.debug_rnglists), .floating, .{});
            unit.debug_rnglists_ni = .wrap(ni);
            // Only once, because this removes all ranges.
            var nw: MappedFile.Node.Writer = undefined;
            ni.writer(gpa, &coff.mf, &nw);
            defer nw.deinit();
            dwarf.genDebugRnglistsHeader(unit, &nw) catch return nw.err.?;
        }
    }
    for (dwarf.units, zcu.module_roots.keys()) |*unit, mod| {
        // What is in a unit that is not alive any more stays valid, and other units can still refer to it.
        if (!unit.alive) continue;
        var nw: MappedFile.Node.Writer = undefined;
        try rewrite(coff, unit.debug_info_header_ni.unwrap().?, &nw);
        defer nw.deinit();
        dwarf.genDebugInfoHeader(zcu, mod, unit, &nw) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return nw.err.?,
        };
        try commit(coff, &nw);
    }
    try debug.genPendingTables(coff);
}

pub fn updateNav(debug: *Debug, coff: *Coff, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) link.Error!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    const mod = zcu.navFileScope(nav_index).mod.?;
    const dwarf = &debug.dwarf;
    const is_extern = nav.getExtern(ip) != null;
    if (is_extern or Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) {
        const gi = try dwarf.getGlobal(nav_index);
        const si = try navSymbol(coff, nav_index);
        const arch = mod.resolved_target.result.cpu.arch;
        var nw: MappedFile.Node.Writer = undefined;
        try rewrite(coff, gi.get(dwarf).debug_info_ni.unwrap().?, &nw);
        defer nw.deinit();
        if (is_extern)
            try dwarf.updateExtern(pt, &nw, arch, si, nav_index)
        else
            try dwarf.updateGlobal(pt, &nw, arch, si, nav_index);
        try commit(coff, &nw);
    } else try dwarf.updateComptimeGlobal(pt, nav_index);
}

pub fn updateContainerType(
    debug: *Debug,
    coff: *Coff,
    pt: Zcu.PerThread,
    ty: InternPool.Index,
    success: bool,
) link.Error!void {
    try debug.dwarf.const_pool.updateContainerType(pt, .{ .coff = coff }, ty, success);
    try debug.dwarf.const_pool.flushPending(pt, .{ .coff = coff });
}

pub fn addConst(debug: *Debug, coff: *Coff, cpi: link.ConstPool.Index, val: InternPool.Index) link.Error!void {
    try debug.dwarf.consts.ensureUnusedCapacity(coff.base.comp.gpa, 1);
    try debug.dwarf.addConst(cpi, val, &addConstEntry);
}
fn addConstEntry(
    lf: *link.File,
    ui: Dwarf.Unit.Index,
    _: link.ConstPool.Index,
) link.Error!MappedFile.Node.Index {
    const coff = lf.cast(.coff).?;
    return addEntry(coff, ui.get(&coff.debug.?.dwarf));
}

pub fn updateConst(
    debug: *Debug,
    coff: *Coff,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
    completeness: enum { incomplete, complete },
) link.Error!void {
    const ip = &pt.zcu.intern_pool;
    const dwarf = &debug.dwarf;
    switch (ip.indexToKey(val)) {
        else => {},
        .@"extern" => return, // `updateNav` writes it
        .func => |func| {
            // The entry belongs to the NAV, which has another value now if the type of the function has
            // changed. If the function has no body in this update, what is there remains right.
            const resolved = ip.getNav(func.owner_nav).resolved orelse return;
            if (resolved.value != val or func.zir_body_inst.resolve(ip) == null) return;
            const fi = try dwarf.getFunc(func.owner_nav);
            if (fi.get(dwarf).code == val) return; // `startFunc` writes it
            try dwarf.removeFuncCode(fi);
        },
    }
    {
        var nw: MappedFile.Node.Writer = undefined;
        try rewrite(coff, Dwarf.Const.get(cpi, dwarf).debug_info_ni.unwrap().?, &nw);
        defer nw.deinit();
        switch (completeness) {
            .incomplete => try dwarf.updateConstIncomplete(pt, &nw, val),
            .complete => try dwarf.updateConst(pt, &nw, val),
        }
        try commit(coff, &nw);
    }
    try coff.genPending(pt);
}

/// Initializes `wip` to write the debug information of a function while `codegen.emitFunction` runs. Call
/// `finishFunc` after that, or `abandonFunc` if there is an error, and then `wip.deinit`. Returns `false`
/// instead if the function has no debug information.
pub fn startFunc(
    debug: *Debug,
    coff: *Coff,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    si: Symbol.Index,
    wip: *Dwarf.WipFunc.Debug,
) Error!bool {
    const nav_index = pt.zcu.funcInfo(func_index).owner_nav;
    const mod = pt.zcu.navFileScope(nav_index).mod.?;
    // Everything else in a stripped module gets debug information, because other modules can refer to it.
    if (mod.strip) return false;
    const dwarf = &debug.dwarf;
    const fi = try dwarf.getFunc(nav_index);
    const func = fi.get(dwarf);
    const ui = dwarf.getUnit(mod);
    if (func.debug_line_ni == .none)
        func.debug_line_ni = .wrap(try addNode(coff, ui.get(dwarf).debug_line_ni.unwrap().?, .floating, .{}));

    wip.wip_func = .{
        .dwarf = dwarf,
        .unit = ui,
        .func = func_index,
        .func_si = @bitCast(si),
        // Windows has another format for this, see `Coff.setUnwindInfo`.
        .frame_format = null,
        .fde_writer = undefined,
        .frame_func_length = undefined,
        .cfi = undefined,
    };
    wip.init(pt, fi);
    func.code = func_index;
    try rewrite(coff, func.debug_info_ni.unwrap().?, &wip.info_writer);
    {
        errdefer wip.info_writer.deinit();
        try rewrite(coff, func.debug_line_ni.unwrap().?, &wip.line_writer);
    }
    errdefer wip.deinit();
    errdefer abandonFunc(wip);
    try wip.startDebugLine();
    try wip.startDebugInfo();
    return true;
}

pub fn abandonFunc(wip: *Dwarf.WipFunc.Debug) void {
    // They are for the new contents.
    wip.fi.get(wip.wip_func.dwarf).line_refs.clearRetainingCapacity();
}

pub fn finishFunc(
    debug: *Debug,
    coff: *Coff,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    wip: *Dwarf.WipFunc.Debug,
    func_length: u64,
) Error!void {
    const ip = &pt.zcu.intern_pool;
    const dwarf = &debug.dwarf;
    try wip.finish(func_length);
    try commit(coff, &wip.info_writer);
    try commit(coff, &wip.line_writer);
    {
        const unit = wip.wip_func.unit.get(dwarf);
        var nw: MappedFile.Node.Writer = undefined;
        unit.debug_rnglists_ni.unwrap().?.writer(pt.zcu.gpa, &coff.mf, &nw);
        defer nw.deinit();
        dwarf.genDebugRnglistsRange(unit, &nw, wip.fi, wip.wip_func.func_si, func_length) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return nw.err.?,
        };
    }
    if (pt.zcu.funcInfo(func_index).analysisUnordered(ip).inferred_error_set) {
        const error_set = ip.getIfExists(.{ .inferred_error_set_type = func_index }).?;
        if (dwarf.const_pool.getIfExists(error_set)) |cpi|
            try debug.updateConst(coff, pt, cpi, error_set, .complete);
    }
}

pub fn lostTracking(debug: *Debug, coff: *Coff, inst: InternPool.TrackedInst.Index) link.Error!void {
    const di = debug.dwarf.getDeclIfExists(inst) orelse return;
    const ni = di.get(&debug.dwarf).debug_info_ni.unwrap() orelse return;
    var nw: MappedFile.Node.Writer = undefined;
    try rewrite(coff, ni, &nw);
    defer nw.deinit();
    debug.dwarf.lostTracking(&nw) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => return error.OutOfMemory,
    };
    try commit(coff, &nw);
}

pub fn updateErrorData(debug: *Debug, coff: *Coff, pt: Zcu.PerThread) link.Error!void {
    if (debug.dwarf.const_pool.getIfExists(.anyerror_type)) |cpi|
        try debug.updateConst(coff, pt, cpi, .anyerror_type, .complete);
}

/// Writes what the contents of other nodes need.
pub fn genPending(debug: *Debug, coff: *Coff, pt: Zcu.PerThread) link.Error!void {
    const dwarf = &debug.dwarf;
    while (dwarf.pending_decl.instance != .none) {
        const pending = dwarf.pending_decl;
        dwarf.pending_decl = .{ .di = undefined, .instance = .none };
        var nw: MappedFile.Node.Writer = undefined;
        try rewrite(coff, pending.di.get(dwarf).debug_info_ni.unwrap().?, &nw);
        defer nw.deinit();
        try dwarf.genDecl(pt, &nw, pending.instance);
        try commit(coff, &nw);
    }
    try debug.genPendingTables(coff);
}
fn genPendingTables(debug: *Debug, coff: *Coff) link.Error!void {
    const gpa = coff.base.comp.gpa;
    const dwarf = &debug.dwarf;
    if (dwarf.debug_addr.anyPending()) {
        var nw: MappedFile.Node.Writer = undefined;
        dwarf.debug_addr.ni.unwrap().?.writer(gpa, &coff.mf, &nw);
        defer nw.deinit();
        try dwarf.genPendingDebugAddr(&nw);
    }
    if (dwarf.debug_str_offsets.anyPending()) {
        var nw: MappedFile.Node.Writer = undefined;
        dwarf.debug_str_offsets.ni.unwrap().?.writer(gpa, &coff.mf, &nw);
        defer nw.deinit();
        try dwarf.genPendingDebugStrOffsets(&nw);
    }
}

/// Completes the contents of all nodes. After this, their sizes do not change any more.
pub fn prepareFlush(debug: *Debug, coff: *Coff, tid: Zcu.PerThread.Id) Error!void {
    const zcu = coff.base.comp.zcu.?;
    const dwarf = &debug.dwarf;
    {
        const active = zcu.activate(tid);
        defer active.deactivate();
        try dwarf.const_pool.flushContainerTypes(active.pt, .{ .coff = coff });
    }
    for (dwarf.units) |*unit| {
        if (!unit.cleanDebugLineHeaderChanged()) continue;
        var nw: MappedFile.Node.Writer = undefined;
        try rewrite(coff, unit.debug_line_header_ni.unwrap().?, &nw);
        defer nw.deinit();
        dwarf.genDebugLineHeader(unit, &nw, zcu) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return nw.err.?,
        };
        try commit(coff, &nw);
    }
    try debug.writePending(coff);
    dwarf.line_refs.apply(dwarf, &coff.mf);
}

/// Makes space for the relocations of an object. None can be added after this.
pub fn placeRelocations(debug: *Debug, coff: *Coff) Error!void {
    if (coff.isImage()) return;
    var counts: std.enums.EnumArray(Section, u32) = .initFill(0);
    for (coff.nodes.items(.tags), 0..) |tag, node_index| {
        if (tag != .debug_node) continue;
        var ri = coff.nodes.get(node_index).debug_node;
        if (ri == .none) continue;
        const count = counts.getPtr(debug.sectionOf(coff, @fromBackingInt(@intCast(node_index))));
        while (ri != .none) : (ri = ri.get(debug).next) count.* += 1;
    }
    for (std.enums.values(Section)) |section|
        try coff.resizeRelocationTable(debug.sectionNumber(coff, section), counts.get(section));
}

/// Everything in the image must be at its final address, and all nodes at their final offsets.
pub fn flush(debug: *Debug, coff: *Coff) void {
    coff.mf.nodes_lock.lock();
    defer coff.mf.nodes_lock.unlock();

    const dwarf = &debug.dwarf;
    assert(dwarf.const_pool.pending.items.len == 0);
    assert(!dwarf.debug_addr.anyPending());
    assert(!dwarf.debug_str_offsets.anyPending());

    for (std.enums.values(Section)) |section| {
        if (!section.hasUnits()) continue;
        const unit = nodeSpace(coff, debug.sections.get(section).first(&coff.mf).unwrap().?);
        debug.finishUnit(section, unit, 0);
    }
    debug.finishUnit(.debug_addr, nodeSpace(coff, dwarf.debug_addr.ni.unwrap().?), dwarf.debug_addr.size(dwarf));
    debug.finishUnit(
        .debug_str_offsets,
        nodeSpace(coff, dwarf.debug_str_offsets.ni.unwrap().?),
        dwarf.debug_str_offsets.size(dwarf),
    );
    for (dwarf.units, 0..) |*unit, unit_index| {
        if (unit.debug_rnglists_ni.unwrap()) |ni| debug.finishUnit(
            .debug_rnglists,
            nodeSpace(coff, ni),
            Dwarf.Rnglists.size(dwarf, @fromBackingInt(@intCast(unit_index))),
        );
        if (unit.debug_info_ni.unwrap()) |ni| debug.finishUnitNode(coff, .debug_info, ni);
        if (unit.debug_line_ni.unwrap()) |ni| debug.finishUnitNode(coff, .debug_line, ni);
    }

    debug.resolveExterns(coff);
    const is_image = coff.isImage();
    // How many relocations of each section are in the table.
    var counts: std.enums.EnumArray(Section, u32) = .initFill(0);
    for (coff.nodes.items(.tags), 0..) |tag, node_index| {
        if (tag != .debug_node) continue;
        var ri = coff.nodes.get(node_index).debug_node;
        if (ri == .none) continue;
        const ni: MappedFile.Node.Index = @fromBackingInt(@intCast(node_index));
        const slice = ni.slice(&coff.mf);
        const section = debug.sectionOf(coff, ni);
        const node_offset = sectionOffset(coff, ni);
        while (ri != .none) {
            const reloc = ri.get(debug);
            const size = switch (reloc.target) {
                .node => dwarf.secOffsetSize(),
                .symbol => @backingInt(dwarf.address_size),
            };
            const value = if (is_image) switch (reloc.target) {
                .node => |target_ni| sectionOffset(coff, target_ni),
                .symbol => |target_si| symbolValue(coff, target_si),
            } else value: {
                const target = debug.objectTarget(coff, reloc.target) orelse break :value 0;
                const count = counts.getPtr(section);
                count.* += 1;
                const sri: Coff.Section.RelocationIndex = @fromBackingInt(count.*);
                const entry = sri.entry(coff, debug.sectionNumber(coff, section)).?;
                coff.targetStore(&entry.virtual_address, @intCast(node_offset + reloc.offset));
                coff.targetStore(&entry.symbol_table_index, target.si.sti(coff).unwrap().?);
                coff.targetStore(&entry.type, @backingInt(target.type));
                break :value target.offset;
            };
            const bytes = slice[reloc.offset..][0..size];
            switch (size) {
                4 => update(bytes, &std.mem.toBytes(std.mem.nativeTo(u32, @intCast(value +% reloc.addend), dwarf.endian))),
                8 => update(bytes, &std.mem.toBytes(std.mem.nativeTo(u64, value +% reloc.addend, dwarf.endian))),
                else => unreachable,
            }
            ri = reloc.next;
        }
    }
    if (is_image) return;
    for (std.enums.values(Section)) |section|
        coff.setNumRelocations(debug.sectionNumber(coff, section), counts.get(section));
}

/// The space from the start of a node to the start of the next one.
fn nodeSpace(coff: *Coff, ni: MappedFile.Node.Index) []u8 {
    const mf = &coff.mf;
    const start, _ = ni.location(mf).resolve(mf);
    const parent_slice = ni.parent(mf).unwrap().?.slicePadding(mf);
    const end = if (ni.next(mf).unwrap()) |next_ni| next_ni.location(mf).resolve(mf)[0] else parent_slice.len;
    return parent_slice[@intCast(start)..@intCast(end)];
}

/// Fills the space between the nodes of a unit, and after them.
fn finishUnitNode(debug: *Debug, coff: *Coff, section: Section, unit_ni: MappedFile.Node.Index) void {
    const mf = &coff.mf;
    const unit = nodeSpace(coff, unit_ni);
    var end: usize = 0;
    var child_oni = unit_ni.first(mf);
    while (child_oni.unwrap()) |ni| : (child_oni = ni.next(mf)) {
        if (ni.position(mf) == .footer) break;
        const offset, const size = ni.location(mf).resolve(mf);
        const padding = unit[end..@intCast(offset)];
        // Only the start of the padding is written.
        var buffer: [16]u8 = undefined;
        var w: Io.Writer = .fixed(&buffer);
        (switch (section) {
            .debug_info => debug.dwarf.genDebugInfoPadding(&w, padding.len),
            .debug_line => Dwarf.genDebugLinePadding(&w, padding.len),
            else => unreachable,
        }) catch unreachable;
        update(padding[0..w.end], w.buffered());
        end = @intCast(offset + size);
    }
    debug.finishUnit(section, unit, end);
}

/// `unit` is the space from the start of a unit to the start of the next one, and its contents end at
/// `end`. The rest becomes a unit without contents if it is large enough. If `end` is 0, that is all.
fn finishUnit(debug: *Debug, section: Section, unit: []u8, end: usize) void {
    const dwarf = &debug.dwarf;
    var w: Io.Writer = .fixed(unit);
    w.end = end;
    // The ends of the lists of children of the module and of the compile unit.
    if (section == .debug_info and end > 0)
        for (0..2) |_| w.writeUleb128(@backingInt(Dwarf.AbbrevCode.null)) catch unreachable;
    const padding_start = w.end;
    if (switch (section) {
        .debug_info => dwarf.genDebugInfoUnitPadding(&w),
        else => dwarf.genUnitPadding(&w),
    }) {
        if (section == .debug_info) dwarf.finishDebugInfoUnitPadding(&w) catch unreachable;
        if (padding_start > 0) dwarf.updateUnitLength(unit, padding_start);
        dwarf.updateUnitLength(unit[padding_start..], unit.len - padding_start);
    } else |_| {
        w.end = padding_start;
        dwarf.updateUnitLength(unit, unit.len);
        switch (section) {
            .debug_abbrev, .debug_line_str, .debug_str => unreachable,
            .debug_info => @memset(w.unusedCapacitySlice(), @backingInt(Dwarf.AbbrevCode.null)),
            .debug_line => Dwarf.genDebugLinePadding(&w, w.unusedCapacityLen()) catch unreachable,
            .debug_addr, .debug_str_offsets => @memset(w.unusedCapacitySlice(), std.math.maxInt(u8)),
            .debug_rnglists => @memset(w.unusedCapacitySlice(), std.dwarf.RLE.end_of_list),
        }
    }
}

/// What a node for the contents of input objects needs to have behind these.
pub const input_padding_size = 32;

/// Hides the space behind the contents of input objects, which end at `end` in `ni`.
pub fn finishInputs(debug: *Debug, coff: *Coff, section: Section, ni: MappedFile.Node.Index, end: u64) void {
    if (section.hasUnits()) debug.finishUnit(section, nodeSpace(coff, ni)[@intCast(end)..], 0);
}

/// Avoids writing to a page of the output file if nothing in it changes.
pub fn update(bytes: []u8, new_bytes: []const u8) void {
    if (!std.mem.eql(u8, bytes, new_bytes)) @memcpy(bytes, new_bytes);
}

pub fn sectionOffset(coff: *Coff, ni: MappedFile.Node.Index) u64 {
    const mf = &coff.mf;
    var section_offset: u64 = 0;
    var parent_ni = ni;
    while (coff.getNode(parent_ni) != .debug_section) {
        const offset, _ = parent_ni.location(mf).resolve(mf);
        section_offset += offset;
        parent_ni = parent_ni.parent(mf).unwrap().?;
    }
    return section_offset;
}

fn sectionOf(debug: *const Debug, coff: *Coff, ni: MappedFile.Node.Index) Section {
    var section_ni = ni;
    while (coff.getNode(section_ni) != .debug_section) section_ni = section_ni.parent(&coff.mf).unwrap().?;
    return for (std.enums.values(Section)) |section| {
        if (debug.sections.get(section) == section_ni) break section;
    } else unreachable;
}

fn sectionNumber(debug: *const Debug, coff: *Coff, section: Section) Symbol.SectionNumber {
    return coff.getNode(debug.sections.get(section)).debug_section.get(coff).section_number;
}

/// What a relocation in an object refers to, or `null` if the address is 0. LLD does not allow a relocation
/// that does nothing.
fn objectTarget(debug: *const Debug, coff: *Coff, target: Reloc.Target) ?struct {
    /// It has an entry in the symbol table.
    si: Symbol.Index,
    offset: u64,
    /// The linker writes an address into all 8 bytes, and the offset in a section into the first 4. The
    /// others are zero, so this is also right for a field of 8 bytes.
    type: std.coff.IMAGE.REL.AMD64,
} {
    switch (target) {
        .node => |ni| return .{
            .si = debug.sectionNumber(coff, debug.sectionOf(coff, ni)).symbol(coff),
            .offset = sectionOffset(coff, ni),
            .type = .SECREL,
        },
        .symbol => |si| {
            const sym = si.get(coff);
            if (sym.ni != .none) return .{
                .si = sym.section_number.symbol(coff),
                .offset = coff.computeSymbolSectionOffset(sym, .image),
                .type = if (std.mem.startsWith(u8, sym.section_number.name(coff).toSlice(coff), ".tls"))
                    .SECREL
                else
                    .ADDR64,
            };
            // Like in an image, debug information alone must not make the linker look for an extern.
            if (sym.gmi != .none) {
                const global_si = sym.gmi.symbol(coff);
                if (global_si.sti(coff) != .none) return .{ .si = global_si, .offset = 0, .type = .ADDR64 };
            }
            return null;
        },
    }
}

/// What is not in the image has the address 0.
pub fn symbolValue(coff: *Coff, si: Symbol.Index) u64 {
    const sym = si.get(coff);
    const ni = sym.ni.unwrap() orelse return 0;
    if (coff.pseudo_section_table.get(.@".tls")) |tls_si| {
        const tls_sym = tls_si.get(coff);
        if (sym.section_number == tls_sym.section_number) {
            var parent_oni = ni.parent(&coff.mf);
            while (parent_oni.unwrap()) |parent_ni| : (parent_oni = parent_ni.parent(&coff.mf))
                if (parent_oni == tls_sym.ni) return sym.rva - tls_sym.rva;
        }
    }
    return coff.optionalHeaderField(.image_base) + sym.rva;
}

fn resolveExterns(debug: *Debug, coff: *Coff) void {
    const ip = &coff.base.comp.zcu.?.intern_pool;
    for (debug.externs.keys(), debug.externs.values()) |nav_index, si| {
        const sym = si.get(coff);
        sym.ni = .none;
        sym.gmi = .none;
        const nav = ip.getNav(nav_index);
        if (nav.resolved == null) continue;
        const @"extern" = nav.getExtern(ip) orelse continue;
        const name = coff.getString(@"extern".name.toSlice(ip)).unwrap() orelse continue;
        const global_sym = (coff.globals.get(name) orelse continue).si.get(coff);
        sym.ni = global_sym.ni;
        sym.rva = global_sym.rva;
        sym.section_number = global_sym.section_number;
        sym.gmi = global_sym.gmi;
    }
}

fn failWrite(coff: *Coff) link.Error {
    return coff.base.comp.link_diags.fail("failed to write debug information: {t}", .{coff.mf.io_err.?});
}

const assert = std.debug.assert;
const Coff = @import("../Coff.zig");
const Debug = @This();
const Dwarf = @import("../Dwarf2.zig");
const Error = link.Error || error{MappedFileIo};
const InternPool = @import("../../InternPool.zig");
const Io = std.Io;
const link = @import("../../link.zig");
const MappedFile = link.MappedFile;
const Node = Coff.Node;
const std = @import("std");
const Symbol = Coff.Symbol;
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
