const std = @import("std");
const testing = std.testing;
const dim = @import("dim.zig");
const Exponent = dim.Exponent;
const ExponentInt = dim.ExponentInt;

/// A single factor in a unit's symbol: a base symbol string raised to a rational
/// exponent (e.g. `m`, `s-2`, `kg^1/2`). Several of these combine into a
/// `SymbolExpression` to spell out a full unit.
pub const SymbolTerm = struct {
    const Self = @This();

    /// The base symbol text, e.g. "m", "kg", "Hz".
    symbol: []const u8,
    /// The exponent applied to `symbol`, stored as an exact fraction.
    exponent: Exponent,

    /// Constructs a term with an explicit exponent.
    pub fn init(symbol: []const u8, exponent: Exponent) Self {
        return .{ .symbol = symbol, .exponent = exponent };
    }

    /// Constructs a term with exponent 1 (the bare symbol).
    pub fn initSymbol(symbol: []const u8) Self {
        return .init(symbol, Exponent.initInt(1));
    }

    /// Constructs a term with an integer exponent.
    pub fn initSymbolInt(symbol: []const u8, value: ExponentInt) Self {
        return .init(symbol, Exponent.initInt(value));
    }

    // Parses the exponent portion of a symbol token into a Fraction. Handles the
    // forms (with optional leading '^' and optional sign):
    //   "1", "-1", "+1", "1/2", "^1/2", "-1/2", "^-1/2"
    // The integer part before any '/' is the numerator; the part after is the
    // denominator (default 1). The result is reduced before returning.
    fn parseExponent(string: []const u8) !Exponent {
        var num: ExponentInt = 1;
        var denum: ExponentInt = 1;
        var str_pos: usize = 0;
        var is_num: bool = true;
        loop: while (str_pos < string.len) {
            switch (string[str_pos]) {
                '^' => str_pos += 1,
                '/' => {
                    is_num = false;
                    str_pos += 1;
                },
                else => {
                    if (is_num) {
                        const end = std.mem.indexOfScalarPos(u8, string, str_pos, '/') orelse string.len;
                        num = try std.fmt.parseInt(ExponentInt, string[str_pos..end], 10);
                        str_pos = end;
                    } else {
                        denum = try std.fmt.parseInt(ExponentInt, string[str_pos..], 10);
                        break :loop;
                    }
                },
            }
        }
        return Exponent.init(num, denum);
    }

    /// `std.fmt` formatting hook. Prints just the symbol when the exponent is 1
    /// (e.g. `m`), otherwise the symbol followed by the exponent (e.g. `s-1/2`).
    pub fn format(self: Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.exponent.eqlScalar(1)) {
            try writer.print("{s}", .{self.symbol});
        } else {
            try writer.print("{s}{f}", .{ self.symbol, self.exponent });
        }
    }
};

/// A unit's full symbolic representation: a product of up to 8 `SymbolTerm`s
/// (e.g. `kg m s-2` for newton). Backed by a fixed-size array rather than a heap
/// allocation, so it can be built and compared entirely at comptime.
///
/// Operations mirror unit composition: `concatenate` multiplies two symbols (adding
/// exponents of matching terms), `inv` negates all exponents, `mulFrac`/`divFrac`
/// scale them for powers and roots. Terms with a resulting exponent of zero are
/// dropped automatically.
pub const SymbolExpression = struct {
    const Self = @This();

    /// Number of populated terms.
    len: usize = 0,
    /// The terms; only the first `len` entries are valid.
    terms: [8]SymbolTerm = [_]SymbolTerm{empty_term} ** 8,

    const empty_term: SymbolTerm = .{ .symbol = "", .exponent = .{ .num = 0, .denum = 1 } };

    /// Puts the expression in canonical form: zero-exponent terms removed, terms
    /// sorted by symbol, unused slots reset. Two expressions denoting the same unit
    /// are then identical, whatever the order of operations that built them.
    // NOTE: Sort like astropy ?: positive exponent first, the symbol name.
    pub fn normalizeInPlace(self: *Self) void {
        var first_empty: usize = 0;
        for (0..self.len) |idx| {
            if (!self.terms[idx].exponent.isZero()) {
                self.terms[first_empty] = self.terms[idx];
                first_empty += 1;
            }
        }

        for (first_empty..8) |k| self.terms[k] = empty_term;
        self.len = first_empty;

        // Insertion sort
        var i: usize = 1;
        while (i < self.len) : (i += 1) {
            var j: usize = i;
            const t = self.terms[i];
            while (j > 0 and std.mem.order(u8, self.terms[j - 1].symbol, t.symbol) == .gt) : (j -= 1) {
                self.terms[j] = self.terms[j - 1];
            }
            self.terms[j] = t;
        }
    }

    /// Builds an expression from a slice of terms (at most 8). Does not merge
    /// duplicate symbols; use `checkDuplicates` afterward if the input may repeat.
    pub fn init(terms: []SymbolTerm) Self {
        if (terms.len > 8) @panic("More than 8 UniqueSymbol were given");
        var result: Self = .{};
        for (0..terms.len) |i| {
            result.terms[i] = terms[i];
        }
        result.len = terms.len;
        result.normalizeInPlace();
        return result;
    }

    /// Builds a single-term expression from one symbol with exponent 1. An empty
    /// string yields an empty expression (the symbol of `UNITLESS`).
    pub fn initUniqueSymbol(comptime symbol: []const u8) Self {
        var result = Self{};
        if (symbol.len == 0) return Self{};
        result.len = 1;
        result.terms[0] = SymbolTerm.initSymbol(symbol);
        return result;
    }

    /// Parses a space-separated symbol string into an expression, e.g. "m s-1" or
    /// "kg m s-2". Each token is split into a leading alphabetic symbol and a
    /// trailing exponent (parsed by `SymbolTerm.parseExponent`). Duplicate symbols
    /// are merged. An empty string yields an empty expression.
    pub fn initFromString(comptime string: []const u8) !Self {
        if (string.len == 0) {
            return Self{};
        }
        var terms: [8]SymbolTerm = undefined;
        var tok_it = std.mem.tokenizeScalar(u8, string, ' ');
        var term_counter: usize = 0;
        while (tok_it.next()) |str| {
            if (term_counter >= 8) @panic("Reach maximum len for SymbolExpression");
            var split_idx: usize = 0;
            inner: while (split_idx < str.len) {
                switch (str[split_idx]) {
                    'a'...'z', 'A'...'Z' => split_idx += 1,
                    else => {
                        break :inner;
                    },
                }
            }
            if (split_idx == 0) return error.InvalidSymbol;
            if (split_idx == str.len) {
                terms[term_counter] = SymbolTerm.initSymbol(str[0..split_idx]);
            } else {
                const exponent: Exponent = try SymbolTerm.parseExponent(str[split_idx..]);
                terms[term_counter] = SymbolTerm.init(str[0..split_idx], exponent);
            }
            term_counter += 1;
        }
        var result: SymbolExpression = .{ .len = term_counter, .terms = terms };
        result.checkDuplicatesInPlace();
        return result;
    }

    /// Returns a copy with duplicate symbols merged (their exponents summed).
    pub fn checkDuplicates(self: Self) Self {
        var result = self;
        result.checkDuplicatesInPlace();
        return result;
    }

    /// In-place variant of `checkDuplicates`: scans for repeated symbols, adds their
    /// exponents into the first occurrence, and removes the rest.
    pub fn checkDuplicatesInPlace(self: *Self) void {
        var result: Self = .{};
        for (self.terms[0..self.len]) |t| result.appendRaw(t);
        result.normalizeInPlace();
        self.* = result;
    }

    /// Returns a copy with `symbol_term` merged in (multiplied into the expression).
    pub fn append(self: Self, symbol_term: SymbolTerm) Self {
        var result = self;
        result.appendInPlace(symbol_term);
        return result;
    }

    /// In-place variant of `append`. If the symbol already exists, its exponent is
    /// increased and the term is dropped if the result reaches zero; otherwise the
    /// term is added. Empty-symbol terms (from multiplying by `UNITLESS`) are ignored.
    /// Panics if the expression is already at capacity (8 terms).
    pub fn appendInPlace(self: *Self, symbol_term: SymbolTerm) void {
        self.appendRaw(symbol_term);
        self.normalizeInPlace();
    }

    // Merges `symbol_term` without normalizing; callers must normalize afterwards.
    fn appendRaw(self: *Self, symbol_term: SymbolTerm) void {
        if (symbol_term.symbol.len == 0) return;
        if (self.indexOfSymbol(symbol_term.symbol)) |idx| {
            self.terms[idx].exponent.addInPlace(symbol_term.exponent) catch unreachable;
        } else {
            if (self.len == 8) @panic("Reach maximum len for SymbolExpression");
            self.terms[self.len] = symbol_term;
            self.len += 1;
        }
    }

    /// Returns the index of the term whose symbol is `symbol_str` (ignoring its
    /// exponent), or null if not present.
    pub fn indexOfSymbol(self: Self, symbol_str: []const u8) ?usize {
        for (0..self.len) |i| {
            if (std.mem.eql(u8, self.terms[i].symbol, symbol_str)) {
                return i;
            }
        }
        return null;
    }

    /// `std.fmt` formatting hook. Joins the terms with spaces, e.g. `kg m s-2`.
    /// An empty expression prints nothing.
    pub fn format(self: Self, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.len == 0) return;
        for (0..self.len - 1) |i| {
            try writer.print("{f} ", .{self.terms[i]});
        }
        try writer.print("{f}", .{self.terms[self.len - 1]});
    }

    /// Returns true if two symbol expressions denote the same symbolic unit. Works by
    /// comparing slot-by-slot the canonical form of each expression.
    pub fn eql(self: Self, other: Self) bool {
        if (self.len != other.len) return false;
        for (self.terms, other.terms) |ta, tb| {
            if (!std.mem.eql(u8, ta.symbol, tb.symbol)) return false;
            if (!ta.exponent.eql(tb.exponent)) return false;
        }
        return true;
    }

    /// Returns a copy with `other`'s terms merged in (symbolic multiplication).
    pub fn concatenate(self: Self, other: Self) Self {
        var result = self;
        result.concatenateInPlace(other);
        return result;
    }

    /// In-place variant of `concatenate`: appends each term of `other`, merging
    /// exponents of matching symbols.
    pub fn concatenateInPlace(self: *Self, other: Self) void {
        for (0..other.len) |i| {
            self.appendRaw(other.terms[i]);
        }
        self.normalizeInPlace();
    }

    /// Returns the symbolic inverse (every exponent negated), e.g. `m s-1` -> `m-1 s`.
    pub fn inv(self: Self) Self {
        var result = self;
        result.invInPlace();
        return result;
    }

    /// In-place variant of `inv`.
    pub fn invInPlace(self: *Self) void {
        for (0..self.len) |i| {
            self.terms[i].exponent.negInPlace() catch unreachable;
        }
    }

    /// In-place: multiplies every term's exponent by `frac` (used when raising the
    /// unit to a rational power).
    pub fn mulFracInPlace(self: *Self, frac: Exponent) void {
        for (0..self.len) |i| {
            self.terms[i].exponent.mulInPlace(frac) catch unreachable;
        }
        self.normalizeInPlace();
    }

    /// Returns a copy with every exponent multiplied by `frac`.
    pub fn mulFrac(self: Self, frac: Exponent) Self {
        var result = self;
        result.mulFracInPlace(frac);
        return result;
    }

    /// In-place: divides every term's exponent by `frac` (used when taking a
    /// rational root of the unit).
    pub fn divFracInPlace(self: *Self, frac: Exponent) void {
        for (0..self.len) |i| {
            self.terms[i].exponent.divInPlace(frac) catch unreachable;
        }
        self.normalizeInPlace();
    }

    /// Returns a copy with every exponent divided by `frac`.
    pub fn divFrac(self: Self, frac: Exponent) Self {
        var result = self;
        result.divFracInPlace(frac);
        return result;
    }
};

test "SymbolTerm init" {
    const symbol1 = SymbolTerm.init("m", try Exponent.init(1, 2));
    const symbol2 = SymbolTerm.initSymbol("s");
    const symbol3 = SymbolTerm.initSymbolInt("kg", -1);

    try testing.expectEqual("m", symbol1.symbol);
    try testing.expectEqual(try Exponent.init(1, 2), symbol1.exponent);
    try testing.expect((1 == symbol2.exponent.denum) and (1 == symbol2.exponent.num));
    try testing.expect(symbol3.exponent.eqlScalar(-1));
}

test "SymbolTerm init comptime" {
    comptime {
        const symbol = SymbolTerm.init("Hz", try Exponent.init(1, 3));
        try testing.expect(3 == symbol.exponent.denum);
    }
}

test "SymbolExpression init" {
    const symbol1 = SymbolTerm.initSymbol("m");
    const symbol2 = SymbolTerm.initSymbolInt("s", -1);

    const terms: [2]SymbolTerm = .{ symbol1, symbol2 };
    const symbol_list: SymbolExpression = .init(@constCast(&terms));

    try testing.expectEqual(2, symbol_list.len);
    try testing.expectEqual(symbol1, symbol_list.terms[0]);
}

test "SymbolTerm parseExponent" {
    // Case m-1/2 m+1/2
    // Case m^-1/2 m^+1/2

    // Case m1
    const exp1: Exponent = try SymbolTerm.parseExponent("1");
    try testing.expectEqual(1, exp1.num);
    try testing.expectEqual(1, exp1.denum);

    // Case m-1
    const exp2: Exponent = try SymbolTerm.parseExponent("-1");
    try testing.expectEqual(-1, exp2.num);
    try testing.expectEqual(1, exp2.denum);

    const exp3: Exponent = try SymbolTerm.parseExponent("+1");
    try testing.expectEqual(1, exp3.num);
    try testing.expectEqual(1, exp3.denum);

    // Case m1/2
    const exp4: Exponent = try SymbolTerm.parseExponent("1/2");
    try testing.expectEqual(1, exp4.num);
    try testing.expectEqual(2, exp4.denum);

    // Case m^1/2
    const exp5: Exponent = try SymbolTerm.parseExponent("^1/2");
    try testing.expectEqual(1, exp5.num);
    try testing.expectEqual(2, exp5.denum);

    // Case m-1/2
    const exp6: Exponent = try SymbolTerm.parseExponent("-1/2");
    try testing.expectEqual(-1, exp6.num);
    try testing.expectEqual(2, exp6.denum);

    // Case m^-1/2
    const exp7: Exponent = try SymbolTerm.parseExponent("^-1/2");
    try testing.expectEqual(-1, exp7.num);
    try testing.expectEqual(2, exp7.denum);
}

test "SymbolTerm format" {
    const symbol1 = SymbolTerm.initSymbol("m");
    const symbol2 = SymbolTerm.init("s", try .init(-1, 2));
    var buf: [8]u8 = undefined;
    const print_res_1 = try std.fmt.bufPrint(&buf, "{f}", .{symbol1});
    try testing.expectEqualSlices(u8, "m", print_res_1);
    const print_res_2 = try std.fmt.bufPrint(&buf, "{f}", .{symbol2});
    try testing.expectEqualSlices(u8, "s-1/2", print_res_2);
}

test "SymbolExpression normalizeInPlace" {
    const empty_term: SymbolTerm = .{ .symbol = "", .exponent = .{ .num = 0, .denum = 1 } };
    const arr: [3]SymbolTerm = .{
        SymbolTerm.initSymbolInt("s", 0),
        SymbolTerm.initSymbolInt("s", -2),
        SymbolTerm.initSymbol("kg"),
    };
    var symb_expr: SymbolExpression = .{ .len = 3, .terms = arr ++ [_]SymbolTerm{empty_term} ** 5 };
    symb_expr.normalizeInPlace();
    try testing.expectEqual(2, symb_expr.len);
    try testing.expectEqualSlices(u8, "kg", symb_expr.terms[0].symbol);
    try testing.expectEqualSlices(u8, "s", symb_expr.terms[1].symbol);
}

test "SymbolExpression initFromString" {
    const symb_expr = try SymbolExpression.initFromString("m s-1");
    try testing.expectEqual(2, symb_expr.len);
    try testing.expectEqualSlices(u8, "m", symb_expr.terms[0].symbol);
    try testing.expectEqualSlices(u8, "s", symb_expr.terms[1].symbol);
    try testing.expect(symb_expr.terms[1].exponent.eqlScalar(-1));
}

test "SymbolExpression indexOfSymbol" {
    const symb_expr: SymbolExpression = try .initFromString("m s-1");
    const symb_meter: SymbolTerm = .initSymbol("m");
    const symb_Hz: SymbolTerm = .initSymbol("Hz");
    try testing.expectEqual(0, symb_expr.indexOfSymbol(symb_meter.symbol));
    try testing.expectEqual(null, symb_expr.indexOfSymbol(symb_Hz.symbol));
}

test "SymbolExpression appendInPlace" {
    var symb_expr: SymbolExpression = try .initFromString("m s-1");
    symb_expr.appendInPlace(SymbolTerm.initSymbol("s"));
    try testing.expectEqual(1, symb_expr.len);
    symb_expr.appendInPlace(SymbolTerm.initSymbol("s"));
    try testing.expectEqual(2, symb_expr.len);
    try testing.expectEqualSlices(u8, "s", symb_expr.terms[1].symbol);
}

test "SymbolExpression checkDuplicatesInPlace" {
    var arr: [3]SymbolTerm = .{
        SymbolTerm.initSymbol("m"),
        SymbolTerm.initSymbolInt("s", -1),
        SymbolTerm.initSymbol("m"),
    };
    var symb_expr: SymbolExpression = .init(&arr);
    try testing.expectEqual(3, symb_expr.len);
    symb_expr.checkDuplicatesInPlace();
    try testing.expectEqual(2, symb_expr.len);
    try testing.expect(symb_expr.terms[0].exponent.eqlScalar(2));
}

test "SymbolExpression invInPlace" {
    var symb_expr: SymbolExpression = try .initFromString("m2 s-3");
    symb_expr.invInPlace();
    try testing.expectEqual(2, symb_expr.len);
    try testing.expect(symb_expr.terms[0].exponent.eqlScalar(-2));
    try testing.expect(symb_expr.terms[1].exponent.eqlScalar(3));
}

test "SymbolExpression concatenateInPlace" {
    var symb_expr_1: SymbolExpression = try .initFromString("m s-1");
    const symb_expr_2: SymbolExpression = try .initFromString("s m");

    symb_expr_1.concatenateInPlace(symb_expr_2);
    try testing.expectEqual(1, symb_expr_1.len);
    try testing.expectEqualSlices(u8, "m", symb_expr_1.terms[0].symbol);
    try testing.expect(symb_expr_1.terms[0].exponent.eqlScalar(2));
}

test "SymbolExpression eql" {
    const symb_expr_1: SymbolExpression = try .initFromString("m s-1 erg2 G");
    const symb_expr_2: SymbolExpression = try .initFromString("s-1 erg2 m G");
    try testing.expect(symb_expr_1.eql(symb_expr_2));
    const symb_expr_3: SymbolExpression = try .initFromString("cm s-1 erg");
    try testing.expect(!symb_expr_1.eql(symb_expr_3));
}

test "SymbolExpression format" {
    var arr: [3]SymbolTerm = .{ SymbolTerm.initSymbol("m"), SymbolTerm.initSymbolInt("s", -2), SymbolTerm.initSymbol("kg") };
    const symb_exp_1: SymbolExpression = .init(&arr);

    var buf: [16]u8 = undefined;
    const print_res_1 = try std.fmt.bufPrint(&buf, "{f}", .{symb_exp_1});
    try testing.expectEqualSlices(u8, "kg m s-2", print_res_1);

    const symb_exp_2: SymbolExpression = .{};
    const print_res_2 = try std.fmt.bufPrint(&buf, "{f}", .{symb_exp_2});
    try testing.expectEqualSlices(u8, "", print_res_2);
}
