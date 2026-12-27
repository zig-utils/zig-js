const std = @import("std");
const regex = @import("regex");
const stack_scan = @import("stack_scan.zig");

pub const TokenKind = enum {
    eof,
    number,
    string,
    template_no_substitution, // `...` — `text` is the raw quasi
    template_head, // `...${ — first raw quasi
    template_middle, // }...${ — raw quasi between substitutions
    template_tail, // }...` — final raw quasi
    regex, // /pattern/flags — `text` is the pattern, `flags` the flag chars
    private_name, // #ident (class private member); `text` includes the `#`
    identifier,
    // punctuation / operators
    plus,
    minus,
    star,
    star_star,
    slash,
    percent,
    plus_plus,
    minus_minus,
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    percent_eq,
    star_star_eq, // **=
    shl_eq, // <<=
    shr_eq, // >>=
    ushr_eq, // >>>=
    amp_eq, // &=
    pipe_eq, // |=
    caret_eq, // ^=
    qq, // ??
    question_dot, // ?.
    amp_amp_eq, // &&=
    pipe_pipe_eq, // ||=
    qq_eq, // ??=
    assign,
    eq, // ==
    eq_strict, // ===
    neq, // !=
    neq_strict, // !==
    lt,
    le,
    gt,
    ge,
    bang,
    amp_amp,
    pipe_pipe,
    amp, // &
    pipe, // |
    caret, // ^
    tilde, // ~
    shl, // <<
    shr, // >>
    ushr, // >>>
    question,
    colon,
    semicolon,
    comma,
    dot,
    ellipsis, // ...
    arrow, // =>
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    at, // @ (decorator)
};

pub const Keyword = enum(u8) {
    none = 0,
    // Unconditional ReservedWords (ECMA-262 12.7.2) + literal keywords
    await,
    @"break",
    case,
    @"catch",
    class,
    @"const",
    @"continue",
    debugger,
    default,
    delete,
    do,
    @"else",
    @"enum",
    @"export",
    extends,
    @"false",
    finally,
    @"for",
    function,
    @"if",
    import,
    in,
    instanceof,
    new,
    @"null",
    @"return",
    super,
    @"switch",
    this,
    throw,
    @"true",
    @"try",
    typeof,
    @"var",
    void,
    @"while",
    with,
    yield,
    // Strict-mode FutureReservedWords
    implements,
    interface,
    let,
    package,
    private,
    protected,
    public,
    static,
    // Contextual keywords & special identifiers
    accessor,
    arguments,
    as,
    async,
    @"defer",
    eval,
    from,
    get,
    meta,
    of,
    set,
    source,
    target,
    using,

    pub inline fn isAlwaysReserved(self: Keyword) bool {
        return switch (self) {
            .@"break",
            .case,
            .@"catch",
            .class,
            .@"const",
            .@"continue",
            .debugger,
            .default,
            .delete,
            .do,
            .@"else",
            .@"enum",
            .@"export",
            .extends,
            .@"false",
            .finally,
            .@"for",
            .function,
            .@"if",
            .import,
            .in,
            .instanceof,
            .new,
            .@"null",
            .@"return",
            .super,
            .@"switch",
            .this,
            .throw,
            .@"true",
            .@"try",
            .typeof,
            .@"var",
            .void,
            .@"while",
            .with,
            => true,
            else => false,
        };
    }

    pub inline fn isStrictReserved(self: Keyword) bool {
        return switch (self) {
            .implements,
            .interface,
            .let,
            .package,
            .private,
            .protected,
            .public,
            .static,
            .yield,
            => true,
            else => false,
        };
    }
};

inline fn kw2(s: *const [2]u8) u16 {
    return @bitCast(s.*);
}
inline fn kw3(s: *const [3]u8) u32 {
    return @as(u32, @as(u16, @bitCast(s[0..2].*))) | (@as(u32, s[2]) << 16);
}
inline fn kw4(s: *const [4]u8) u32 {
    return @bitCast(s.*);
}
inline fn kw567(comptime n: usize, s: *const [n]u8) u64 {
    const lo: u32 = @bitCast(s[0..4].*);
    const hi: u32 = @bitCast(s[n - 4 .. n].*);
    return @as(u64, lo) | (@as(u64, hi) << 32);
}
inline fn kw8(s: *const [8]u8) u64 {
    return @bitCast(s.*);
}

/// O(1) length-and-word-packed keyword classifier run once when an identifier
/// token is lexed. Returns `.none` for ordinary identifiers without scanning a
/// string table or calling `mem.eql` (#496 / #1224).
pub fn classifyKeyword(text: []const u8) Keyword {
    if (text.len < 2 or text.len > 10) return .none;
    const c0 = text[0];
    if (c0 < 'a' or c0 > 'y') return .none;
    return switch (text.len) {
        2 => switch (kw2(text[0..2])) {
            comptime kw2("as") => .as,
            comptime kw2("do") => .do,
            comptime kw2("if") => .@"if",
            comptime kw2("in") => .in,
            comptime kw2("of") => .of,
            else => .none,
        },
        3 => switch (kw3(text[0..3])) {
            comptime kw3("for") => .@"for",
            comptime kw3("get") => .get,
            comptime kw3("let") => .let,
            comptime kw3("new") => .new,
            comptime kw3("set") => .set,
            comptime kw3("try") => .@"try",
            comptime kw3("var") => .@"var",
            else => .none,
        },
        4 => switch (kw4(text[0..4])) {
            comptime kw4("case") => .case,
            comptime kw4("else") => .@"else",
            comptime kw4("enum") => .@"enum",
            comptime kw4("eval") => .eval,
            comptime kw4("from") => .from,
            comptime kw4("meta") => .meta,
            comptime kw4("null") => .@"null",
            comptime kw4("this") => .this,
            comptime kw4("true") => .@"true",
            comptime kw4("void") => .void,
            comptime kw4("with") => .with,
            else => .none,
        },
        5 => switch (kw567(5, text[0..5])) {
            comptime kw567(5, "async") => .async,
            comptime kw567(5, "await") => .await,
            comptime kw567(5, "break") => .@"break",
            comptime kw567(5, "catch") => .@"catch",
            comptime kw567(5, "class") => .class,
            comptime kw567(5, "const") => .@"const",
            comptime kw567(5, "defer") => .@"defer",
            comptime kw567(5, "false") => .@"false",
            comptime kw567(5, "super") => .super,
            comptime kw567(5, "throw") => .throw,
            comptime kw567(5, "using") => .using,
            comptime kw567(5, "while") => .@"while",
            comptime kw567(5, "yield") => .yield,
            else => .none,
        },
        6 => switch (kw567(6, text[0..6])) {
            comptime kw567(6, "delete") => .delete,
            comptime kw567(6, "export") => .@"export",
            comptime kw567(6, "import") => .import,
            comptime kw567(6, "public") => .public,
            comptime kw567(6, "return") => .@"return",
            comptime kw567(6, "source") => .source,
            comptime kw567(6, "static") => .static,
            comptime kw567(6, "switch") => .@"switch",
            comptime kw567(6, "target") => .target,
            comptime kw567(6, "typeof") => .typeof,
            else => .none,
        },
        7 => switch (kw567(7, text[0..7])) {
            comptime kw567(7, "default") => .default,
            comptime kw567(7, "extends") => .extends,
            comptime kw567(7, "finally") => .finally,
            comptime kw567(7, "package") => .package,
            comptime kw567(7, "private") => .private,
            else => .none,
        },
        8 => switch (kw8(text[0..8])) {
            comptime kw8("accessor") => .accessor,
            comptime kw8("continue") => .@"continue",
            comptime kw8("debugger") => .debugger,
            comptime kw8("function") => .function,
            else => .none,
        },
        9 => switch (kw8(text[0..8])) {
            comptime kw8("argument") => if (text[8] == 's') .arguments else .none,
            comptime kw8("interfac") => if (text[8] == 'e') .interface else .none,
            comptime kw8("protecte") => if (text[8] == 'd') .protected else .none,
            else => .none,
        },
        10 => switch (kw8(text[0..8])) {
            comptime kw8("instance") => if (kw2(text[8..10]) == comptime kw2("of")) .instanceof else .none,
            comptime kw8("implemen") => if (kw2(text[8..10]) == comptime kw2("ts")) .implements else .none,
            else => .none,
        },
        else => .none,
    };
}

pub const Token = struct {
    /// Slice into the original source for identifiers/strings (decoded for
    /// strings) and the raw lexeme otherwise.
    text: []const u8,
    /// Kind-specific 16-byte payload (number f64, regex flags slice, i128 BigInt,
    /// or oversized BigInt decimal slice) packed as two u64 words so `Token`
    /// stays 56 bytes (8-byte aligned) in both Debug and Release modes.
    extra_lo: u64 = 0,
    extra_hi: u64 = 0,
    pos: usize,
    /// Byte offset just past the token's raw lexeme (the lexer cursor after the
    /// scan). Unlike `pos + text.len`, this is exact for decoded strings, so it
    /// lets callers slice the original source (e.g. `Function.prototype.toString`).
    end: usize = 0,
    kind: TokenKind,
    /// Pre-classified keyword for `.identifier` tokens (including escaped forms;
    /// callers check `escaped_identifier` where escapes disqualify a keyword).
    keyword: Keyword = .none,
    /// A legacy octal (`0123`) or non-octal-decimal (`08`) integer literal —
    /// a SyntaxError in strict mode (the parser checks).
    legacy_octal: bool = false,
    /// A `123n` BigInt literal. When `has_bigint_text` is true, `extra_lo/hi`
    /// holds a canonical decimal slice too large for the i128 fast path.
    is_bigint: bool = false,
    has_bigint_text: bool = false,
    /// True when an IdentifierName token contained at least one `\u` escape.
    escaped_identifier: bool = false,
    /// True when at least one ECMAScript LineTerminator appeared in the trivia
    /// immediately preceding this token (including inside a `/* ... */` comment).
    line_terminator_before: bool = false,

    comptime {
        std.debug.assert(@sizeOf(Token) == 56);
    }

    pub inline fn numberValue(self: Token) f64 {
        return @bitCast(self.extra_lo);
    }

    pub inline fn regexFlags(self: Token) []const u8 {
        if (self.kind != .regex or self.extra_hi == 0) return "";
        return @as([*]const u8, @ptrFromInt(self.extra_lo))[0..self.extra_hi];
    }

    pub inline fn bigintValue(self: Token) i128 {
        const words: [2]u64 = .{ self.extra_lo, self.extra_hi };
        return @bitCast(words);
    }

    pub inline fn bigintText(self: Token) ?[]const u8 {
        if (!self.has_bigint_text) return null;
        if (self.extra_hi == 0) return "";
        return @as([*]const u8, @ptrFromInt(self.extra_lo))[0..self.extra_hi];
    }

    pub inline fn fromNumber(text: []const u8, pos: usize, value: f64, legacy_octal: bool) Token {
        return .{
            .kind = .number,
            .text = text,
            .extra_lo = @bitCast(value),
            .pos = pos,
            .legacy_octal = legacy_octal,
        };
    }

    pub inline fn fromRegex(pattern: []const u8, flags: []const u8, pos: usize) Token {
        return .{
            .kind = .regex,
            .text = pattern,
            .extra_lo = if (flags.len == 0) 0 else @intFromPtr(flags.ptr),
            .extra_hi = flags.len,
            .pos = pos,
        };
    }

    pub inline fn fromBigInt(text: []const u8, pos: usize, value: i128) Token {
        const words: [2]u64 = @bitCast(value);
        return .{
            .kind = .number,
            .text = text,
            .extra_lo = words[0],
            .extra_hi = words[1],
            .pos = pos,
            .is_bigint = true,
        };
    }

    pub inline fn fromBigIntText(text: []const u8, pos: usize, decimal: []const u8) Token {
        return .{
            .kind = .number,
            .text = text,
            .extra_lo = if (decimal.len == 0) 0 else @intFromPtr(decimal.ptr),
            .extra_hi = decimal.len,
            .pos = pos,
            .is_bigint = true,
            .has_bigint_text = true,
        };
    }

    comptime {
        std.debug.assert(@sizeOf(Token) <= 56);
    }
};

/// `StackExhausted` is a resource failure like `OutOfMemory`, not a grammar
/// error: source nested deeper than the native stack allows (#936). Boundaries
/// report it as `RangeError: Maximum call stack size exceeded.`.
pub const LexError = error{ UnexpectedCharacter, UnterminatedString, UnterminatedComment, InvalidNumber, OutOfMemory, StackExhausted };

pub const DiagnosticReason = enum {
    generic,
    invalid_character,
    invalid_identifier_escape,
    invalid_unicode_identifier_escape,
    numeric_identifier,
    numeric_escaped_identifier,
    missing_hex_digits,
    missing_binary_digits,
    missing_octal_digits,
    missing_exponent_digits,
    invalid_hex_string_escape,
    invalid_unicode_string_escape,
    unterminated_string_escape,
    unterminated_string,
    unterminated_comment,
};

pub fn isSyntaxError(err: anyerror) bool {
    return switch (err) {
        error.UnexpectedCharacter,
        error.UnterminatedString,
        error.UnterminatedComment,
        error.InvalidNumber,
        => true,
        else => false,
    };
}

pub fn fallbackDiagnosticMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.UnexpectedCharacter => "Invalid character",
        error.UnterminatedString => "Unexpected end of script",
        error.UnterminatedComment => "Multiline comment was not closed properly",
        error.InvalidNumber => "Invalid numeric literal",
        else => @errorName(err),
    };
}

/// ECMAScript selects one of these lexical goal symbols at each parser
/// boundary. They differ only at `/`: InputElementDiv emits division tokens,
/// while InputElementRegExp scans a complete regular-expression literal.
pub const LexicalGoal = enum { div, regexp, automatic };

const identifier_property: u8 = 1 << 0;
const identifier_escaped: u8 = 1 << 1;
const identifier_for_await: u8 = 1 << 2;
const identifier_expression_flags = identifier_property | identifier_escaped;

/// A single-pass JavaScript tokenizer for the v1 expression/statement subset.
/// String escapes are decoded into freshly allocated buffers in `arena`.
pub const Lexer = struct {
    src: []const u8,
    i: usize = 0,
    arena: std.mem.Allocator,
    /// Previous significant token, used to disambiguate `/` (division vs the
    /// start of a regex literal).
    prev_kind: TokenKind = .eof,
    prev_keyword: Keyword = .none,
    prev_identifier_context: u8 = 0,
    last_update_postfix: bool = false,
    /// Set while trivia before the next token is consumed. This lets `++` and
    /// `--` distinguish their restricted postfix form without rescanning the
    /// source gap.
    line_terminator_before_token: bool = false,
    /// Parenthesis depth plus the innermost depth opened by a control statement
    /// head. The scalar covers ordinary control flow; only simultaneously open
    /// control heads need overflow storage. A closing control `)` can then admit
    /// the following statement's regular-expression literal.
    paren_depth: usize = 0,
    control_paren_depth: usize = 0,
    outer_control_paren_depths: std.ArrayListUnmanaged(usize) = .empty,
    last_rparen_control: bool = false,
    last_identifier_escaped: bool = false,
    last_error_reason: DiagnosticReason = .generic,
    last_error_offset: usize = std.math.maxInt(usize),
    last_error_start: usize = 0,
    /// Brace depth for each active TemplateSubstitution. A zero top entry means
    /// the next `}` selects TemplateMiddle or TemplateTail instead of the
    /// ordinary punctuator. Substitution contents otherwise use this lexer's
    /// normal token rules; no byte-level shadow scanner or recursive re-lexing
    /// exists.
    template_brace_depths: std.ArrayListUnmanaged(usize) = .empty,
    /// A compact 512-bit stack of brace kinds (1 = object literal `{`, 0 = block `{`),
    /// to resolve the `}`-then-`/` ambiguity: `{…} / x` divides an object literal,
    /// whereas a block `}` allows a regex. 64B instead of 512B keeps Lexer copies small.
    brace_obj: [8]u64 = @splat(0),
    brace_top: u16 = 0,
    brace_overflow: usize = 0,
    last_rbrace_object: bool = false,
    pending_function_expr_mask: u64 = 0,
    prev_async_expr_allowed: bool = false,
    /// Annex B B.1.3 HTML-like comments (`<!--` … and line-leading `-->` …).
    /// Allowed in Script source, forbidden in Module source. The lexer records
    /// the first accepted comment so a Module parser can reject the same token
    /// stream without a second scan.
    html_comments: bool = true,
    first_html_comment_offset: ?usize = null,
    /// Whether only trivia (and possibly a line terminator) has been seen since
    /// the previous significant token — true at the start of input. A line-
    /// leading `-->` is an HTML close comment only in this state.
    at_line_start: bool = true,
    /// Whether any PrivateIdentifier (`#name`) token has been scanned. Source
    /// without one cannot reference a private name, so the parser skips its
    /// whole-tree private-name check.
    saw_private_name: bool = false,
    /// When true (set by `Parser`), `.div` and `.regexp` scans defer
    /// automatic-goal regex-heuristic bookkeeping (`brace_top`, `paren_depth`,
    /// `control_paren_depth`, `prev_identifier_context`, etc.) until
    /// `syncRegexContext` is called before an `.automatic` lookahead (#496 / #1225).
    lazy_regex_context: bool = false,
    /// Number of tokens in the parser's token buffer whose automatic-goal
    /// regex context has already been folded into this `Lexer` snapshot.
    regex_context_synced: usize = 0,

    const max_brace_obj_depth: usize = 512;

    inline fn setBraceObj(self: *Lexer, idx: usize, is_obj: bool) void {
        const word = idx >> 6;
        const bit: u64 = @as(u64, 1) << @as(u6, @truncate(idx));
        if (is_obj) {
            self.brace_obj[word] |= bit;
        } else {
            self.brace_obj[word] &= ~bit;
        }
    }

    inline fn getBraceObj(self: *const Lexer, idx: usize) bool {
        const word = idx >> 6;
        const bit: u64 = @as(u64, 1) << @as(u6, @truncate(idx));
        return (self.brace_obj[word] & bit) != 0;
    }

    pub fn init(arena: std.mem.Allocator, src: []const u8) Lexer {
        // Nesting guards probe this thread's stack bounds. The lexer is the
        // common first phase for standalone and evaluated parses, so register
        // here before the parser recurses over source nesting (#936).
        stack_scan.registerThreadBounds();
        return .{ .src = src, .arena = arena };
    }

    pub fn initOptions(arena: std.mem.Allocator, src: []const u8, html_comments: bool) Lexer {
        stack_scan.registerThreadBounds(); // see `init`
        return .{ .src = src, .arena = arena, .html_comments = html_comments };
    }

    pub fn errorOffset(self: *const Lexer) usize {
        return if (self.last_error_offset == std.math.maxInt(usize))
            @min(self.i, self.src.len)
        else
            self.last_error_offset;
    }

    pub fn diagnosticMessage(self: *const Lexer, allocator: std.mem.Allocator, err: anyerror) std.mem.Allocator.Error![]const u8 {
        const start = @min(self.last_error_start, self.src.len);
        const raw_end = switch (self.last_error_reason) {
            .invalid_character, .invalid_identifier_escape, .invalid_unicode_identifier_escape => self.i,
            .numeric_escaped_identifier => self.rawEscapedIdentifierEnd(start),
            else => self.errorOffset(),
        };
        // The quoted spelling is whole code points: an offending non-ASCII
        // character can leave the cursor inside its UTF-8 sequence, and a
        // message holding half a sequence is not a valid string.
        const end = codePointBoundaryAfter(self.src, @max(start, @min(raw_end, self.src.len)));
        const spelling = self.src[codePointBoundaryBefore(self.src, start)..end];
        return switch (self.last_error_reason) {
            .invalid_character => std.fmt.allocPrint(allocator, "Invalid character: '{s}'", .{spelling}),
            .invalid_identifier_escape => std.fmt.allocPrint(allocator, "Invalid escape in identifier: '{s}'", .{spelling}),
            .invalid_unicode_identifier_escape => std.fmt.allocPrint(allocator, "Invalid unicode escape in identifier: '{s}'", .{spelling}),
            .numeric_identifier => "No identifiers allowed directly after numeric literal",
            .numeric_escaped_identifier => std.fmt.allocPrint(allocator, "Unexpected identifier '{s}'", .{spelling}),
            .missing_hex_digits => "No hexadecimal digits after '0x'",
            .missing_binary_digits => "No binary digits after '0b'",
            .missing_octal_digits => "No octal digits after '0o'",
            .missing_exponent_digits => "Non-number found after exponent indicator",
            .invalid_hex_string_escape => "\\x can only be followed by a hex character sequence",
            .invalid_unicode_string_escape => "\\u can only be followed by a Unicode character sequence",
            .unterminated_string_escape => "Unterminated string constant",
            .unterminated_string => "Unexpected end of script",
            .unterminated_comment => "Multiline comment was not closed properly",
            .generic => fallbackDiagnosticMessage(err),
        };
    }

    fn isContinuationByte(byte: u8) bool {
        return byte & 0xC0 == 0x80;
    }

    fn codePointBoundaryBefore(src: []const u8, offset: usize) usize {
        var index = @min(offset, src.len);
        while (index > 0 and index < src.len and isContinuationByte(src[index])) index -= 1;
        return index;
    }

    fn codePointBoundaryAfter(src: []const u8, offset: usize) usize {
        var index = @min(offset, src.len);
        while (index < src.len and isContinuationByte(src[index])) index += 1;
        return index;
    }

    pub fn restoreErrorDiagnostic(self: *Lexer, saved: *const Lexer) void {
        self.last_error_offset = saved.last_error_offset;
        self.last_error_start = saved.last_error_start;
        self.last_error_reason = saved.last_error_reason;
    }

    fn fail(self: *Lexer, err: LexError, reason: DiagnosticReason, start: usize) LexError {
        self.last_error_start = @min(start, self.src.len);
        self.last_error_reason = reason;
        self.last_error_offset = @min(self.i, self.src.len);
        return err;
    }

    fn failAt(self: *Lexer, err: LexError, reason: DiagnosticReason, start: usize, offset: usize) LexError {
        self.last_error_start = @min(start, self.src.len);
        self.last_error_reason = reason;
        self.last_error_offset = @min(offset, self.src.len);
        return err;
    }

    pub fn htmlCommentOffset(self: *const Lexer) ?usize {
        return self.first_html_comment_offset;
    }

    /// Copy the scanner state for a disposable parser lookahead. The two
    /// variable-depth stacks need independent backing: a speculative pop/push
    /// must not overwrite the committed lexer's retained entries.
    pub fn fork(self: *const Lexer, allocator: std.mem.Allocator) LexError!Lexer {
        var result = self.*;
        result.arena = allocator;
        result.outer_control_paren_depths = .empty;
        result.template_brace_depths = .empty;
        try result.outer_control_paren_depths.appendSlice(allocator, self.outer_control_paren_depths.items);
        errdefer result.outer_control_paren_depths.deinit(allocator);
        try result.template_brace_depths.appendSlice(allocator, self.template_brace_depths.items);
        return result;
    }

    /// Whether the next token might begin with `/`, judged from the source
    /// without moving the cursor. False only when the next significant byte is
    /// certainly something else: trivia this cannot classify cheaply (non-ASCII
    /// bytes, HTML-like comments, an unterminated block comment) answers true.
    /// A parser lookahead uses it to snapshot the scanner only before a slash.
    pub fn nextTokenMayBeSlash(self: *const Lexer) bool {
        var j = self.i;
        const src = self.src;
        while (j < src.len) {
            switch (src[j]) {
                ' ', '\t', '\n', '\r', 0x0B, 0x0C => j += 1,
                '/' => {
                    if (j + 1 >= src.len) return true;
                    if (src[j + 1] == '/') {
                        j += 2;
                        while (j < src.len and src[j] != '\n' and src[j] != '\r') : (j += 1) {
                            if (src[j] >= 0x80) return true;
                        }
                    } else if (src[j + 1] == '*') {
                        j = (std.mem.indexOfPos(u8, src, j + 2, "*/") orelse return true) + 2;
                    } else return true;
                },
                // Possible HTML-like comments and a hashbang are trivia too.
                '<' => return std.mem.startsWith(u8, src[j + 1 ..], "!--"),
                '-' => return std.mem.startsWith(u8, src[j + 1 ..], "->"),
                '#' => return j == 0,
                else => |c| return c >= 0x80,
            }
        }
        return false;
    }

    fn peek(self: *Lexer) u8 {
        return if (self.i < self.src.len) self.src[self.i] else 0;
    }

    fn peek2(self: *Lexer) u8 {
        return if (self.i + 1 < self.src.len) self.src[self.i + 1] else 0;
    }

    const TriviaClass = enum(u8) {
        none,
        space_tab,
        newline,
        vt_ff,
        slash,
        html_punct,
        non_ascii,
    };

    const trivia_class_table: [256]TriviaClass = blk: {
        var table: [256]TriviaClass = @splat(.none);
        table[' '] = .space_tab;
        table['\t'] = .space_tab;
        table['\n'] = .newline;
        table['\r'] = .newline;
        table[0x0B] = .vt_ff;
        table[0x0C] = .vt_ff;
        table['/'] = .slash;
        table['<'] = .html_punct;
        table['-'] = .html_punct;
        for (128..256) |b| table[b] = .non_ascii;
        break :blk table;
    };

    const IdentPartClass = enum(u8) {
        stop_ascii,
        ident_ascii,
        escape_or_non_ascii,
    };

    const ident_part_table: [256]IdentPartClass = blk: {
        var table: [256]IdentPartClass = @splat(.stop_ascii);
        for ('a'..('z' + 1)) |b| table[b] = .ident_ascii;
        for ('A'..('Z' + 1)) |b| table[b] = .ident_ascii;
        for ('0'..('9' + 1)) |b| table[b] = .ident_ascii;
        table['_'] = .ident_ascii;
        table['$'] = .ident_ascii;
        table['\\'] = .escape_or_non_ascii;
        for (128..256) |b| table[b] = .escape_or_non_ascii;
        break :blk table;
    };

    fn skipTrivia(self: *Lexer) LexError!void {
        const src = self.src;
        var pos = self.i;
        if (pos >= src.len) return;
        if (trivia_class_table[src[pos]] == .none) return;

        const Vec = @Vector(16, u8);
        const spaces: Vec = @splat(' ');
        const tabs: Vec = @splat('\t');
        while (pos < src.len) {
            const c = src[pos];
            switch (trivia_class_table[c]) {
                .none => break,
                .space_tab => {
                    pos += 1;
                    // Fast scalar check for 1-3 inter-token spaces/tabs (avoids
                    // AArch64 NEON movemask emulation overhead on single spaces).
                    if (pos < src.len and (src[pos] == ' ' or src[pos] == '\t')) {
                        pos += 1;
                        if (pos < src.len and (src[pos] == ' ' or src[pos] == '\t')) {
                            pos += 1;
                            if (pos < src.len and (src[pos] == ' ' or src[pos] == '\t')) {
                                pos += 1;
                                while (pos + 16 <= src.len) {
                                    const chunk: Vec = src[pos..][0..16].*;
                                    const ws = (chunk == spaces) | (chunk == tabs);
                                    const non_ws: u16 = @bitCast(~ws);
                                    if (non_ws != 0) {
                                        pos += @ctz(non_ws);
                                        break;
                                    }
                                    pos += 16;
                                }
                                while (pos < src.len and (src[pos] == ' ' or src[pos] == '\t')) pos += 1;
                            }
                        }
                    }
                },
                .newline => {
                    pos += 1;
                    self.at_line_start = true; // a `-->` after this is an HTML close comment
                    self.line_terminator_before_token = true;
                },
                .vt_ff => {
                    pos += 1;
                },
                .slash => {
                    if (pos + 1 >= src.len) break;
                    const c2 = src[pos + 1];
                    if (c2 == '/') {
                        self.i = pos + 2;
                        self.skipSingleLineCommentBody();
                        pos = self.i;
                    } else if (c2 == '*') {
                        self.i = pos;
                        const comment_start = pos;
                        const had_nl = self.skipBlockComment() catch return self.failAt(LexError.UnterminatedComment, .unterminated_comment, comment_start, comment_start);
                        pos = self.i;
                        // A block comment containing a line terminator counts as a
                        // LineTerminatorSequence for the purpose of a following `-->`.
                        if (had_nl) {
                            self.at_line_start = true;
                            self.line_terminator_before_token = true;
                        }
                    } else break;
                },
                .html_punct => {
                    if (self.html_comments and c == '<' and pos + 3 < src.len and
                        src[pos + 1] == '!' and src[pos + 2] == '-' and src[pos + 3] == '-')
                    {
                        // SingleLineHTMLOpenComment `<!--` — always a line comment.
                        if (self.first_html_comment_offset == null) self.first_html_comment_offset = pos;
                        self.i = pos + 4;
                        self.skipSingleLineCommentBody();
                        pos = self.i;
                    } else if (self.html_comments and self.at_line_start and c == '-' and
                        pos + 2 < src.len and src[pos + 1] == '-' and src[pos + 2] == '>')
                    {
                        // SingleLineHTMLCloseComment `-->` — a line comment only when it
                        // is the first non-trivia content of a line (or of the input).
                        if (self.first_html_comment_offset == null) self.first_html_comment_offset = pos;
                        self.i = pos + 3;
                        self.skipSingleLineCommentBody();
                        pos = self.i;
                    } else break;
                },
                .non_ascii => {
                    // Unicode whitespace (NBSP, U+2000–200A, …) or line terminators
                    // (U+2028/U+2029) and the BOM are all trivia between tokens.
                    const len = std.unicode.utf8ByteSequenceLength(c) catch break;
                    if (pos + len > src.len) break;
                    const cp = std.unicode.utf8Decode(src[pos .. pos + len]) catch break;
                    if (isLineTermCp(cp)) {
                        pos += len;
                        self.at_line_start = true;
                        self.line_terminator_before_token = true;
                    } else if (isSpaceCp(cp)) {
                        pos += len;
                    } else break;
                },
            }
        }
        self.i = pos;
    }

    /// Skip a `/* … */` block comment (cursor at the opening `/`). Returns whether
    /// the comment body contained a line terminator. Errors if unterminated.
    fn skipBlockComment(self: *Lexer) error{Unterminated}!bool {
        self.i += 2; // `/*`
        var had_nl = false;
        const Vec = @Vector(16, u8);
        const stars: Vec = @splat('*');
        const lfs: Vec = @splat('\n');
        const crs: Vec = @splat('\r');
        const high_bit: Vec = @splat(0x80);
        const zero: Vec = @splat(0);
        while (self.i + 1 < self.src.len) {
            while (self.i + 16 <= self.src.len) {
                const chunk: Vec = self.src[self.i..][0..16].*;
                const stop = (chunk == stars) | (chunk == lfs) | (chunk == crs) | ((chunk & high_bit) != zero);
                const mask: u16 = @bitCast(stop);
                if (mask != 0) {
                    self.i += @ctz(mask);
                    break;
                }
                self.i += 16;
            }
            if (self.i + 1 >= self.src.len) break;
            if (self.src[self.i] == '*' and self.src[self.i + 1] == '/') {
                self.i += 2; // `*/`
                return had_nl;
            }
            const ch = self.src[self.i];
            if (ch == '\n' or ch == '\r') {
                had_nl = true;
            } else if (ch >= 0x80) {
                const len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
                if (self.i + len <= self.src.len) {
                    const cp = std.unicode.utf8Decode(self.src[self.i .. self.i + len]) catch 0;
                    if (isLineTermCp(cp)) had_nl = true;
                }
            }
            self.i += 1;
        }
        return error.Unterminated;
    }

    fn skipSingleLineCommentBody(self: *Lexer) void {
        const Vec = @Vector(16, u8);
        const lfs: Vec = @splat('\n');
        const crs: Vec = @splat('\r');
        const high_bit: Vec = @splat(0x80);
        const zero: Vec = @splat(0);
        while (self.i < self.src.len) {
            while (self.i + 16 <= self.src.len) {
                const chunk: Vec = self.src[self.i..][0..16].*;
                const stop = (chunk == lfs) | (chunk == crs) | ((chunk & high_bit) != zero);
                const mask: u16 = @bitCast(stop);
                if (mask != 0) {
                    self.i += @ctz(mask);
                    break;
                }
                self.i += 16;
            }
            if (self.i >= self.src.len) break;
            const ch = self.src[self.i];
            if (ch == '\n' or ch == '\r') break;
            if (ch >= 0x80) {
                const len = std.unicode.utf8ByteSequenceLength(ch) catch {
                    self.i += 1;
                    continue;
                };
                if (self.i + len > self.src.len) {
                    self.i += 1;
                    continue;
                }
                const cp = std.unicode.utf8Decode(self.src[self.i .. self.i + len]) catch {
                    self.i += len;
                    continue;
                };
                if (isLineTermCp(cp)) break;
                self.i += len;
            } else {
                self.i += 1;
            }
        }
    }

    const ascii_ident_start: [256]bool = blk: {
        var t: [256]bool = @splat(false);
        for ('a'..'z' + 1) |ch| t[ch] = true;
        for ('A'..'Z' + 1) |ch| t[ch] = true;
        t['_'] = true;
        t['$'] = true;
        break :blk t;
    };

    const ascii_ident_part: [256]bool = blk: {
        var t = ascii_ident_start;
        for ('0'..'9' + 1) |ch| t[ch] = true;
        break :blk t;
    };

    inline fn isIdentStart(c: u8) bool {
        return ascii_ident_start[c];
    }

    inline fn isIdentPart(c: u8) bool {
        return ascii_ident_part[c];
    }

    /// ECMAScript WhiteSpace code points (TAB/VT/FF/SP handled as ASCII above)
    /// plus the BOM, which the spec treats as white space.
    pub fn isSpaceCp(cp: u21) bool {
        return switch (cp) {
            0x0009, 0x000B, 0x000C, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
            else => false,
        };
    }

    /// ECMAScript LineTerminator code points.
    fn isLineTermCp(cp: u21) bool {
        return cp == 0x000A or cp == 0x000D or cp == 0x2028 or cp == 0x2029;
    }

    fn lineTerminatorLenAt(self: *Lexer, idx: usize) ?usize {
        return lineTerminatorLen(self.src, idx);
    }

    /// ECMAScript IdentifierStart: `$`, `_`, or Unicode ID_Start. Keep ASCII
    /// local; non-ASCII scalars share the generated Unicode 17 authority used
    /// by RegExp named captures.
    fn isIdStartCp(cp: u21) bool {
        if (cp < 0x80) return isIdentStart(@intCast(cp));
        return regex.unicode.isIdentifierStart(cp);
    }

    /// ECMAScript IdentifierPart adds `$`, U+200C, and U+200D to Unicode
    /// ID_Continue. The dependency API owns those grammar additions too.
    fn isIdContinueCp(cp: u21) bool {
        if (cp < 0x80) return isIdentPart(@intCast(cp));
        return regex.unicode.isIdentifierContinue(cp);
    }

    /// The byte length of the validated IdentifierStart at `self.i`. Zero is an
    /// explicit sentinel for a `\u` escape, whose decoded length is known only
    /// after the failure-propagating owned path consumes it.
    fn identStartLen(self: *Lexer) ?usize {
        const c = self.src[self.i];
        if (isIdentStart(c)) return 1;
        if (c == '\\' and self.peek2() == 'u') return 0;
        if (c < 0x80) return null;
        const len = std.unicode.utf8ByteSequenceLength(c) catch return null;
        if (self.i + len > self.src.len) return null;
        const cp = std.unicode.utf8Decode(self.src[self.i .. self.i + len]) catch return null;
        return if (isIdStartCp(cp)) len else null;
    }

    /// Scan an IdentifierName from `self.i`, returning its *decoded* text: `\u`
    /// escapes resolved to UTF-8 and raw Unicode letters copied through. Fast
    /// path — a pure-ASCII name with no escape — returns a zero-copy source
    /// slice, so the common case allocates nothing.
    fn lexIdentName(self: *Lexer, validated_start_len: usize) LexError![]const u8 {
        return self.lexIdentNameWithOwnedPrefix("", validated_start_len);
    }

    /// Find the raw end of an escaped IdentifierName without decoding or
    /// allocating. This is used only to retain the offending spelling after a
    /// numeric literal; the committed lexer cursor remains at the backslash so
    /// structured source coordinates still identify the start of the token.
    fn rawEscapedIdentifierEnd(self: *const Lexer, start: usize) usize {
        var cursor = start;
        while (cursor < self.src.len) {
            const c = self.src[cursor];
            if (c == '\\') {
                if (cursor + 1 >= self.src.len or self.src[cursor + 1] != 'u') break;
                cursor += 2;
                if (cursor < self.src.len and self.src[cursor] == '{') {
                    cursor += 1;
                    while (cursor < self.src.len and self.src[cursor] != '}') cursor += 1;
                    if (cursor < self.src.len) cursor += 1;
                } else {
                    cursor = @min(cursor + 4, self.src.len);
                }
                continue;
            }
            if (c < 0x80) {
                if (!isIdentPart(c)) break;
                cursor += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch break;
            if (cursor + len > self.src.len) break;
            const cp = std.unicode.utf8Decode(self.src[cursor .. cursor + len]) catch break;
            if (!isIdContinueCp(cp)) break;
            cursor += len;
        }
        return cursor;
    }

    /// `owned_prefix` participates only when an escape requires owned storage.
    /// Private names pass `#` so their decoder builds the complete token once;
    /// the ordinary source-backed path still returns only the identifier span.
    /// A non-zero `validated_start_len` consumes the already checked ASCII or
    /// Unicode start exactly once; zero leaves the leading escape for decoding.
    fn lexIdentNameTail(self: *Lexer, start: usize, owned_prefix: []const u8) LexError![]const u8 {
        const src = self.src;
        while (self.i < src.len) {
            const c = src[self.i];
            switch (ident_part_table[c]) {
                .ident_ascii => self.i += 1,
                .stop_ascii => break,
                .escape_or_non_ascii => {
                    if (c == '\\') return self.lexEscapedIdentName(start, false, owned_prefix);
                    const len = std.unicode.utf8ByteSequenceLength(c) catch break;
                    if (self.i + len > src.len) break;
                    const cp = std.unicode.utf8Decode(src[self.i .. self.i + len]) catch break;
                    if (!isIdContinueCp(cp)) break;
                    self.i += len;
                },
            }
        }
        self.last_identifier_escaped = false;
        return src[start..self.i];
    }

    fn lexIdentNameWithOwnedPrefix(self: *Lexer, owned_prefix: []const u8, validated_start_len: usize) LexError![]const u8 {
        const start = self.i;
        if (validated_start_len == 0) {
            // identStartLen uses zero only for a leading `\u` escape. Entering
            // the owned decoder directly removes first-vs-part work from every
            // raw continuation byte while preserving its failure path.
            if (self.src[self.i] != '\\') return self.failAt(LexError.UnexpectedCharacter, .invalid_character, self.i, self.i);
            return self.lexEscapedIdentName(start, true, owned_prefix);
        }
        self.i += validated_start_len;
        return self.lexIdentNameTail(start, owned_prefix);
    }

    /// Continue an IdentifierName scan after its first escape. The ordinary
    /// path above keeps its source-slice-only loop; only escaped names carry
    /// decode state and owned storage.
    fn lexEscapedIdentName(self: *Lexer, start: usize, first_in: bool, owned_prefix: []const u8) LexError![]const u8 {
        var decoded: std.ArrayListUnmanaged(u8) = .empty;
        var prefix_pending = true;
        var raw_start = start;
        var first = first_in;
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c == '\\') {
                const escape_start = self.i;
                self.i += 1;
                if (self.peek() != 'u') return self.failAt(LexError.UnexpectedCharacter, .invalid_identifier_escape, start, escape_start);
                self.i += 1; // 'u'
                const cp = self.scanUnicodeEscapeCp() catch |err|
                    return self.failAt(err, .invalid_unicode_identifier_escape, start, escape_start);
                if (!(if (first) isIdStartCp(cp) else isIdContinueCp(cp)))
                    return self.failAt(LexError.UnexpectedCharacter, .invalid_unicode_identifier_escape, start, escape_start);
                var encoded: [4]u8 = undefined;
                const encoded_len = std.unicode.utf8Encode(cp, &encoded) catch
                    return self.failAt(LexError.UnexpectedCharacter, .invalid_unicode_identifier_escape, start, escape_start);
                // Decode during the validating scan. Ordinary source bytes stay
                // borrowed until an escape requires owned storage, then move in
                // contiguous spans rather than one append per byte.
                if (prefix_pending) {
                    try decoded.appendSlice(self.arena, owned_prefix);
                    prefix_pending = false;
                }
                try decoded.appendSlice(self.arena, self.src[raw_start..escape_start]);
                try decoded.appendSlice(self.arena, encoded[0..encoded_len]);
                raw_start = self.i;
                first = false;
                continue;
            }
            if (c < 0x80) {
                if (!(if (first) isIdentStart(c) else isIdentPart(c))) break;
                self.i += 1;
            } else {
                const len = std.unicode.utf8ByteSequenceLength(c) catch break;
                if (self.i + len > self.src.len) break;
                const cp = std.unicode.utf8Decode(self.src[self.i .. self.i + len]) catch break;
                if (!(if (first) isIdStartCp(cp) else isIdContinueCp(cp))) break;
                self.i += len;
            }
            first = false;
        }
        self.last_identifier_escaped = true;
        try decoded.appendSlice(self.arena, self.src[raw_start..self.i]);
        return decoded.toOwnedSlice(self.arena);
    }

    /// Decode and advance past a `\u` escape's digits. `self.i` points just
    /// past the `u`.
    fn scanUnicodeEscapeCp(self: *Lexer) LexError!u21 {
        if (self.peek() == '{') {
            self.i += 1;
            const ds = self.i;
            while (self.i < self.src.len and self.src[self.i] != '}') self.i += 1;
            if (self.i >= self.src.len or self.i == ds) return LexError.UnexpectedCharacter;
            // Only hex digits are allowed — `std.fmt.parseInt` would otherwise
            // silently accept a `_` separator (`\u{0_0}`), which JS forbids.
            for (self.src[ds..self.i]) |d| if (!std.ascii.isHex(d)) return LexError.UnexpectedCharacter;
            const cp = std.fmt.parseInt(u21, self.src[ds..self.i], 16) catch return LexError.UnexpectedCharacter;
            if (cp > 0x10FFFF) return LexError.UnexpectedCharacter;
            self.i += 1; // '}'
            return cp;
        } else {
            const ds = self.i;
            var k: usize = 0;
            while (k < 4) : (k += 1) {
                if (self.i >= self.src.len or !std.ascii.isHex(self.src[self.i])) return LexError.UnexpectedCharacter;
                self.i += 1;
            }
            return std.fmt.parseInt(u21, self.src[ds..self.i], 16) catch return LexError.UnexpectedCharacter;
        }
    }

    pub fn next(self: *Lexer) LexError!Token {
        return self.nextWithGoal(.automatic);
    }

    fn updateRegexContext(self: *Lexer, t: Token) LexError!void {
        const prev = self.prev_kind;
        const prev_kw = self.prev_keyword;
        const prev_identifier_context = self.prev_identifier_context;
        const prev_async_expr = self.prev_async_expr_allowed;
        self.prev_async_expr_allowed = false;
        switch (t.kind) {
            .identifier => {
                if (!t.escaped_identifier and t.keyword == .@"async" and prev != .dot and prev != .question_dot) {
                    self.prev_async_expr_allowed = functionExprAllowed(prev, prev_kw);
                } else if (t.keyword == .function) {
                    const allowed = functionExprAllowed(prev, prev_kw) or
                        (prev == .identifier and prev_kw == .@"async" and !t.line_terminator_before and prev_async_expr);
                    if (self.paren_depth < 64) {
                        const bit = @as(u64, 1) << @intCast(self.paren_depth);
                        if (allowed) {
                            self.pending_function_expr_mask |= bit;
                        } else {
                            self.pending_function_expr_mask &= ~bit;
                        }
                    }
                }
                var identifier_context: u8 = 0;
                if (prev == .dot or prev == .question_dot)
                    identifier_context |= identifier_property;
                if (t.escaped_identifier) identifier_context |= identifier_escaped;
                if (!t.escaped_identifier and t.keyword == .await and
                    prev == .identifier and prev_identifier_context == 0 and
                    prev_kw == .@"for")
                    identifier_context |= identifier_for_await;
                if (identifier_context != 0 or self.prev_identifier_context != 0)
                    self.prev_identifier_context = identifier_context;
            },
            .lbrace => {
                const bit: u64 = if (self.paren_depth < 64) (@as(u64, 1) << @intCast(self.paren_depth)) else 0;
                const function_expr_body = (self.pending_function_expr_mask & bit) != 0 and prev == .rparen;
                if (function_expr_body) self.pending_function_expr_mask &= ~bit;
                if (self.brace_top < max_brace_obj_depth and self.brace_overflow == 0) {
                    self.setBraceObj(self.brace_top, function_expr_body or bracePosIsObject(prev, prev_kw));
                    self.brace_top += 1;
                } else {
                    self.brace_overflow += 1;
                }
            },
            .rbrace => {
                if (self.brace_overflow > 0) {
                    self.brace_overflow -= 1;
                    self.last_rbrace_object = false;
                } else {
                    self.last_rbrace_object = if (self.brace_top > 0) blk: {
                        self.brace_top -= 1;
                        break :blk self.getBraceObj(self.brace_top);
                    } else false;
                }
            },
            .lparen => {
                self.paren_depth += 1;
                if (controlHeadBeforeParen(prev, prev_kw, prev_identifier_context)) {
                    if (self.control_paren_depth != 0)
                        try self.outer_control_paren_depths.append(self.arena, self.control_paren_depth);
                    self.control_paren_depth = self.paren_depth;
                }
            },
            .rparen => {
                self.last_rparen_control = false;
                if (self.paren_depth != 0) {
                    if (self.control_paren_depth == self.paren_depth) {
                        self.last_rparen_control = true;
                        self.control_paren_depth = self.outer_control_paren_depths.pop() orelse 0;
                    }
                    self.paren_depth -= 1;
                }
            },
            .plus_plus, .minus_minus => {
                self.last_update_postfix = !t.line_terminator_before and tokenEndsExpression(
                    prev,
                    prev_kw,
                    prev_identifier_context,
                    self.last_rbrace_object,
                    self.last_rparen_control,
                );
            },
            .semicolon, .colon, .eof => {
                if (self.paren_depth < 64) {
                    self.pending_function_expr_mask &= ~(@as(u64, 1) << @intCast(self.paren_depth));
                }
            },
            else => {},
        }
        self.prev_kind = t.kind;
        self.prev_keyword = t.keyword;
    }

    /// Lazily catch up automatic-goal regex-vs-division context from the
    /// already-lexed token prefix before running `.automatic` lookahead.
    pub fn syncRegexContext(self: *Lexer, tokens: []const Token) LexError!void {
        if (!self.lazy_regex_context) return;
        while (self.regex_context_synced < tokens.len) : (self.regex_context_synced += 1) {
            try self.updateRegexContext(tokens[self.regex_context_synced]);
        }
    }

    /// Batch-lex an InputElementDiv run directly into `tokens` (stopping after
    /// `.eof`, `.slash`, or `.slash_eq`). Writes each 56-byte `Token` directly
    /// into its destination slot and defers regex-heuristic bookkeeping when
    /// `self.lazy_regex_context` is true (#496 / #1225).
    pub fn fillDivRun(
        self: *Lexer,
        tokens: *std.ArrayListUnmanaged(Token),
        allocator: std.mem.Allocator,
        first_goal: LexicalGoal,
    ) LexError!void {
        var goal = first_goal;
        while (true) {
            if (tokens.items.len == tokens.capacity) {
                const grow = @max(@min(tokens.capacity, 8192), 256);
                tokens.ensureUnusedCapacity(allocator, grow) catch {
                    tokens.ensureUnusedCapacity(allocator, 1) catch {
                        if (self.last_error_offset == std.math.maxInt(usize))
                            self.last_error_offset = @min(self.i, self.src.len);
                        return error.OutOfMemory;
                    };
                };
            }
            const slot = tokens.addOneAssumeCapacity();
            self.line_terminator_before_token = false;
            const tok_val = self.nextRaw(goal) catch |err| {
                tokens.items.len -= 1;
                if (self.last_error_offset == std.math.maxInt(usize))
                    self.last_error_offset = @min(self.i, self.src.len);
                return err;
            };
            self.at_line_start = false;
            slot.* = tok_val;
            slot.end = self.i;
            slot.line_terminator_before = self.line_terminator_before_token;
            if (self.template_brace_depths.items.len != 0) {
                const depth = &self.template_brace_depths.items[self.template_brace_depths.items.len - 1];
                if (slot.kind == .lbrace) {
                    depth.* += 1;
                } else if (slot.kind == .rbrace) {
                    std.debug.assert(depth.* != 0);
                    depth.* -= 1;
                }
            }
            if (!self.lazy_regex_context) {
                try self.updateRegexContext(slot.*);
            }
            switch (slot.kind) {
                .eof, .slash, .slash_eq => return,
                else => goal = .div,
            }
        }
    }

    pub fn nextWithGoal(self: *Lexer, goal: LexicalGoal) LexError!Token {
        self.line_terminator_before_token = false;
        var t = self.nextRaw(goal) catch |err| {
            if (self.last_error_offset == std.math.maxInt(usize))
                self.last_error_offset = @min(self.i, self.src.len);
            return err;
        };
        // A real token has been scanned: a subsequent `-->` is only an HTML close
        // comment once a fresh line terminator (set in skipTrivia) precedes it.
        self.at_line_start = false;
        t.end = self.i;
        t.line_terminator_before = self.line_terminator_before_token;
        if (self.template_brace_depths.items.len != 0) {
            const depth = &self.template_brace_depths.items[self.template_brace_depths.items.len - 1];
            if (t.kind == .lbrace) {
                depth.* += 1;
            } else if (t.kind == .rbrace) {
                // A zero-depth `}` was consumed above as a template
                // continuation, so every ordinary `}` here closes a nested
                // brace inside the substitution.
                std.debug.assert(depth.* != 0);
                depth.* -= 1;
            }
        }
        if (!self.lazy_regex_context or goal == .automatic) {
            try self.updateRegexContext(t);
            if (self.lazy_regex_context) self.regex_context_synced += 1;
        }
        return t;
    }

    /// Replace the just-scanned division punctuator with the RegExp literal
    /// selected by the parser's InputElementRegExp goal. A slash changes none
    /// of the structural lexer stacks, so rewinding this one token preserves
    /// the exact template/trivia state while advancing the real lexer past the
    /// complete literal.
    pub fn reinterpretSlashAsRegex(self: *Lexer, slash: Token) LexError!Token {
        std.debug.assert(slash.kind == .slash or slash.kind == .slash_eq);
        std.debug.assert(self.i == slash.end);
        const had_lt = slash.line_terminator_before;
        self.i = slash.pos;
        var t = try self.nextWithGoal(.regexp);
        t.line_terminator_before = had_lt;
        self.line_terminator_before_token = had_lt;
        return t;
    }

    /// True when a `/` here begins a regex literal rather than division — i.e.
    /// the previous token does not end an expression.
    fn regexAllowed(self: *Lexer) bool {
        return switch (self.prev_kind) {
            .number, .string, .template_no_substitution, .template_tail, .regex, .private_name, .rbracket => false,
            .rparen => self.last_rparen_control,
            .plus_plus, .minus_minus => !self.last_update_postfix,
            // A `}` that closed an object literal ends an expression (division);
            // one that closed a block does not (regex allowed).
            .rbrace => !self.last_rbrace_object,
            // `return /re/` starts a literal, while `x / y` and
            // `object.return / y` use division.
            .identifier => (self.prev_identifier_context & identifier_expression_flags) == 0 and
                isOperandKeywordTag(self.prev_keyword),
            else => true,
        };
    }

    const FirstByteClass = enum(u8) {
        punct,
        single_punct,
        ident_ascii,
        digit,
        quote,
        template,
        hash,
        dot,
        backslash_or_non_ascii,
    };

    const single_char_token_table: [256]TokenKind = blk: {
        var table: [256]TokenKind = @splat(.eof);
        table['('] = .lparen;
        table[')'] = .rparen;
        table['{'] = .lbrace;
        table['['] = .lbracket;
        table[']'] = .rbracket;
        table[';'] = .semicolon;
        table[','] = .comma;
        table[':'] = .colon;
        table['~'] = .tilde;
        break :blk table;
    };

    const first_byte_table: [256]FirstByteClass = blk: {
        var table: [256]FirstByteClass = @splat(.punct);
        table['('] = .single_punct;
        table[')'] = .single_punct;
        table['{'] = .single_punct;
        table['['] = .single_punct;
        table[']'] = .single_punct;
        table[';'] = .single_punct;
        table[','] = .single_punct;
        table[':'] = .single_punct;
        table['~'] = .single_punct;
        for ('a'..('z' + 1)) |b| table[b] = .ident_ascii;
        for ('A'..('Z' + 1)) |b| table[b] = .ident_ascii;
        table['_'] = .ident_ascii;
        table['$'] = .ident_ascii;
        for ('0'..('9' + 1)) |b| table[b] = .digit;
        table['"'] = .quote;
        table['\''] = .quote;
        table['`'] = .template;
        table['#'] = .hash;
        table['.'] = .dot;
        table['\\'] = .backslash_or_non_ascii;
        for (128..256) |b| table[b] = .backslash_or_non_ascii;
        break :blk table;
    };

    fn nextRaw(self: *Lexer, goal: LexicalGoal) LexError!Token {
        try self.skipTrivia();
        const start = self.i;
        if (self.i >= self.src.len) {
            if (self.template_brace_depths.items.len != 0)
                return self.fail(LexError.UnterminatedString, .unterminated_string, start);
            return .{ .kind = .eof, .text = "", .pos = start };
        }

        const c = self.src[self.i];
        switch (first_byte_table[c]) {
            .single_punct => {
                self.i = start + 1;
                return tok(single_char_token_table[c], self.src[start .. start + 1], start);
            },
            .ident_ascii => {
                const src = self.src;
                var pos = start + 1;
                while (pos < src.len) {
                    switch (ident_part_table[src[pos]]) {
                        .ident_ascii => pos += 1,
                        .stop_ascii => {
                            self.i = pos;
                            self.last_identifier_escaped = false;
                            const name = src[start..pos];
                            return .{
                                .kind = .identifier,
                                .text = name,
                                .pos = start,
                                .keyword = classifyKeyword(name),
                                .escaped_identifier = false,
                            };
                        },
                        .escape_or_non_ascii => {
                            self.i = pos;
                            const name = try self.lexIdentNameTail(start, "");
                            return .{
                                .kind = .identifier,
                                .text = name,
                                .pos = start,
                                .keyword = classifyKeyword(name),
                                .escaped_identifier = self.last_identifier_escaped,
                            };
                        },
                    }
                }
                self.i = pos;
                self.last_identifier_escaped = false;
                const name = src[start..pos];
                return .{
                    .kind = .identifier,
                    .text = name,
                    .pos = start,
                    .keyword = classifyKeyword(name),
                    .escaped_identifier = false,
                };
            },
            .digit => {
                const num = try self.lexNumber();
                if (self.i < self.src.len) {
                    if (std.ascii.isDigit(self.src[self.i]))
                        return self.fail(LexError.UnexpectedCharacter, .numeric_identifier, start);
                    if (self.identStartLen()) |identifier_start_len| {
                        if (identifier_start_len == 0) {
                            const identifier_start = self.i;
                            return self.fail(LexError.UnexpectedCharacter, .numeric_escaped_identifier, identifier_start);
                        }
                        return self.fail(LexError.UnexpectedCharacter, .numeric_identifier, start);
                    }
                }
                return num;
            },
            .quote => return self.lexString(),
            .template => return self.lexTemplateStart(),
            .dot => {
                if (std.ascii.isDigit(self.peek2())) {
                    const num = try self.lexNumber();
                    if (self.i < self.src.len) {
                        if (std.ascii.isDigit(self.src[self.i]))
                            return self.fail(LexError.UnexpectedCharacter, .numeric_identifier, start);
                        if (self.identStartLen()) |identifier_start_len| {
                            if (identifier_start_len == 0) {
                                const identifier_start = self.i;
                                return self.fail(LexError.UnexpectedCharacter, .numeric_escaped_identifier, identifier_start);
                            }
                            return self.fail(LexError.UnexpectedCharacter, .numeric_identifier, start);
                        }
                    }
                    return num;
                }
            },
            .hash => {
                // HashbangComment (`#!...`) — only valid at the very start of the source.
                if (self.peek2() == '!' and start == 0) {
                    self.i += 2;
                    self.skipSingleLineCommentBody();
                    return self.nextRaw(goal);
                }
                // Private names (#ident) for class private members; the name after the
                // `#` may itself use Unicode letters or `\u` escapes.
                self.i += 1; // '#'
                const start_len = self.identStartLen() orelse
                    return self.failAt(LexError.UnexpectedCharacter, .invalid_character, start, start);
                const name = try self.lexIdentNameWithOwnedPrefix("#", start_len);
                self.saw_private_name = true;
                const text = if (self.last_identifier_escaped) name else self.src[start..self.i];
                return .{ .kind = .private_name, .text = text, .pos = start };
            },
            .backslash_or_non_ascii => {
                if (self.identStartLen()) |start_len| {
                    const name = try self.lexIdentName(start_len);
                    return .{
                        .kind = .identifier,
                        .text = name,
                        .pos = start,
                        .keyword = classifyKeyword(name),
                        .escaped_identifier = self.last_identifier_escaped,
                    };
                }
            },
            .punct => {
                // A substitution-closing `}` is part of TemplateMiddle/TemplateTail,
                // not an ordinary punctuator.
                if (c == '}' and self.template_brace_depths.items.len != 0 and
                    self.template_brace_depths.items[self.template_brace_depths.items.len - 1] == 0)
                    return self.lexTemplateContinuation();
            },
        }

        // Operators / punctuation
        self.i += 1;
        switch (c) {
            '+' => {
                if (self.peek() == '+') {
                    self.i += 1;
                    return tok(.plus_plus, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.plus_eq, self.src[start..self.i], start);
                }
                return tok(.plus, self.src[start..self.i], start);
            },
            '-' => {
                if (self.peek() == '-') {
                    self.i += 1;
                    return tok(.minus_minus, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.minus_eq, self.src[start..self.i], start);
                }
                return tok(.minus, self.src[start..self.i], start);
            },
            '*' => {
                if (self.peek() == '*') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.star_star_eq, self.src[start..self.i], start);
                    }
                    return tok(.star_star, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.star_eq, self.src[start..self.i], start);
                }
                return tok(.star, self.src[start..self.i], start);
            },
            '/' => {
                if (goal == .regexp or (goal == .automatic and self.regexAllowed())) {
                    self.i = start; // rewind to the opening `/`
                    return self.lexRegex();
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.slash_eq, self.src[start..self.i], start);
                }
                return tok(.slash, self.src[start..self.i], start);
            },
            '%' => {
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.percent_eq, self.src[start..self.i], start);
                }
                return tok(.percent, self.src[start..self.i], start);
            },
            '(' => return tok(.lparen, self.src[start..self.i], start),
            ')' => return tok(.rparen, self.src[start..self.i], start),
            '{' => return tok(.lbrace, self.src[start..self.i], start),
            '}' => return tok(.rbrace, self.src[start..self.i], start),
            '[' => return tok(.lbracket, self.src[start..self.i], start),
            ']' => return tok(.rbracket, self.src[start..self.i], start),
            ';' => return tok(.semicolon, self.src[start..self.i], start),
            ',' => return tok(.comma, self.src[start..self.i], start),
            '.' => {
                if (self.peek() == '.' and self.peek2() == '.') {
                    self.i += 2;
                    return tok(.ellipsis, self.src[start..self.i], start);
                }
                return tok(.dot, self.src[start..self.i], start);
            },
            '?' => {
                if (self.peek() == '?') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.qq_eq, self.src[start..self.i], start);
                    }
                    return tok(.qq, self.src[start..self.i], start);
                }
                // `?.` optional chaining — but `?.5` is the conditional `?` then `.5`.
                if (self.peek() == '.' and !std.ascii.isDigit(self.peek2())) {
                    self.i += 1;
                    return tok(.question_dot, self.src[start..self.i], start);
                }
                return tok(.question, self.src[start..self.i], start);
            },
            ':' => return tok(.colon, self.src[start..self.i], start),
            '<' => {
                if (self.peek() == '<') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.shl_eq, self.src[start..self.i], start);
                    }
                    return tok(.shl, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.le, self.src[start..self.i], start);
                }
                return tok(.lt, self.src[start..self.i], start);
            },
            '>' => {
                if (self.peek() == '>') {
                    self.i += 1;
                    if (self.peek() == '>') {
                        self.i += 1;
                        if (self.peek() == '=') {
                            self.i += 1;
                            return tok(.ushr_eq, self.src[start..self.i], start);
                        }
                        return tok(.ushr, self.src[start..self.i], start);
                    }
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.shr_eq, self.src[start..self.i], start);
                    }
                    return tok(.shr, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.ge, self.src[start..self.i], start);
                }
                return tok(.gt, self.src[start..self.i], start);
            },
            '=' => {
                if (self.peek() == '>') {
                    self.i += 1;
                    return tok(.arrow, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.eq_strict, self.src[start..self.i], start);
                    }
                    return tok(.eq, self.src[start..self.i], start);
                }
                return tok(.assign, self.src[start..self.i], start);
            },
            '!' => {
                if (self.peek() == '=') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.neq_strict, self.src[start..self.i], start);
                    }
                    return tok(.neq, self.src[start..self.i], start);
                }
                return tok(.bang, self.src[start..self.i], start);
            },
            '&' => {
                if (self.peek() == '&') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.amp_amp_eq, self.src[start..self.i], start);
                    }
                    return tok(.amp_amp, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.amp_eq, self.src[start..self.i], start);
                }
                return tok(.amp, self.src[start..self.i], start);
            },
            '|' => {
                if (self.peek() == '|') {
                    self.i += 1;
                    if (self.peek() == '=') {
                        self.i += 1;
                        return tok(.pipe_pipe_eq, self.src[start..self.i], start);
                    }
                    return tok(.pipe_pipe, self.src[start..self.i], start);
                }
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.pipe_eq, self.src[start..self.i], start);
                }
                return tok(.pipe, self.src[start..self.i], start);
            },
            '^' => {
                if (self.peek() == '=') {
                    self.i += 1;
                    return tok(.caret_eq, self.src[start..self.i], start);
                }
                return tok(.caret, self.src[start..self.i], start);
            },
            '~' => return tok(.tilde, self.src[start..self.i], start),
            '@' => return tok(.at, self.src[start..self.i], start),
            else => return self.failAt(
                LexError.UnexpectedCharacter,
                if (c == '\\') .invalid_identifier_escape else .invalid_character,
                start,
                start,
            ),
        }
    }

    const clinger_pow10 = [23]f64{
        1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,
        1e8,  1e9,  1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
        1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    };

    const hex_digit_table: [256]u8 = blk: {
        var table: [256]u8 = @splat(0xff);
        for ('0'..('9' + 1)) |b| table[b] = @intCast(b - '0');
        for ('a'..('f' + 1)) |b| table[b] = @intCast(10 + (b - 'a'));
        for ('A'..('F' + 1)) |b| table[b] = @intCast(10 + (b - 'A'));
        break :blk table;
    };

    fn lexNumber(self: *Lexer) LexError!Token {
        const start = self.i;
        // Radix prefixes: 0x / 0o / 0b (digits may use `_` separators).
        if (self.peek() == '0' and self.peek2() != 0) {
            const p2 = self.peek2();
            // Single-pass fast path for plain hex integer literals (`0x[0-9a-fA-F]+`)
            // fitting in `u64` without separators or BigInt suffix.
            if (p2 == 'x' or p2 == 'X') {
                const ds = start + 2;
                var j = ds;
                var acc: u64 = 0;
                var hex_ok = true;
                while (j < self.src.len) {
                    const d = hex_digit_table[self.src[j]];
                    if (d == 0xff) break;
                    if (acc > 0x0fff_ffff_ffff_ffff) {
                        hex_ok = false;
                        break;
                    }
                    acc = (acc << 4) | d;
                    j += 1;
                }
                if (hex_ok and j > ds) {
                    const tail: u8 = if (j < self.src.len) self.src[j] else 0;
                    if (tail != '_' and tail != 'n') {
                        self.i = j;
                        return Token.fromNumber(self.src[start..j], start, @floatFromInt(acc), false);
                    }
                }
            }
            const radix: ?u8 = switch (p2) {
                'x', 'X' => 16,
                'o', 'O' => 8,
                'b', 'B' => 2,
                else => null,
            };
            if (radix) |r| {
                self.i += 2;
                const ds = self.i;
                while (self.i < self.src.len and (isRadixDigit(self.src[self.i], r) or self.src[self.i] == '_')) self.i += 1;
                if (self.i == ds or !separatorsValid(self.src[ds..self.i], r)) {
                    const reason: DiagnosticReason = if (self.i == ds or self.src[ds] == '_') switch (r) {
                        2 => .missing_binary_digits,
                        8 => .missing_octal_digits,
                        16 => .missing_hex_digits,
                        else => unreachable,
                    } else .numeric_identifier;
                    return self.failAt(LexError.InvalidNumber, reason, start, start);
                }
                const cleaned = try stripSeparators(self.arena, self.src[ds..self.i]);
                if (self.peek() == 'n') {
                    self.i += 1; // `0xFFn` — a BigInt literal.
                    if (std.fmt.parseInt(u128, cleaned, r)) |n| {
                        if (n <= @as(u128, @intCast(std.math.maxInt(i128))))
                            return Token.fromBigInt(self.src[start..self.i], start, @intCast(n));
                    } else |_| {}
                    return Token.fromBigIntText(self.src[start..self.i], start, try radixDigitsToDecimal(self.arena, cleaned, r));
                }
                const n: f64 = if (std.fmt.parseInt(u128, cleaned, r)) |integer|
                    @floatFromInt(integer)
                else |_|
                    try radixIntegerToF64(cleaned, r);
                return Token.fromNumber(self.src[start..self.i], start, n, false);
            }
        }
        // Single-pass fast path for plain decimal integers (`0` or `[1-9][0-9]{0,14}`)
        // and Clinger (1990) exact IEEE-754 decimal floats / exponents (`<= 15`
        // significant digits, effective exponent in `-22..22`, or `23..37` when
        // `mantissa * 10^(exp-22) < 10^15 < 2^53`). Both operands are exact in
        // binary64, so a single hardware mul/div yields the exact IEEE-754 result.
        const first_ch = self.src[start];
        if ((first_ch >= '0' and first_ch <= '9') or first_ch == '.') {
            var j = start;
            var mantissa: u64 = 0;
            var sig_digits: u32 = 0;
            var ok = true;

            if (first_ch == '0') {
                j = start + 1;
                // Leading `0` followed by a digit is a legacy octal or non-octal-decimal
                // literal; preserve exact slow-path semantics and strict-mode flags.
                if (j < self.src.len and self.src[j] >= '0' and self.src[j] <= '9') {
                    ok = false;
                }
            } else if (first_ch != '.') {
                while (j < self.src.len) {
                    const ch = self.src[j];
                    if (ch < '0' or ch > '9') break;
                    if (sig_digits < 15) {
                        mantissa = mantissa * 10 + (ch - '0');
                        sig_digits += 1;
                        j += 1;
                    } else {
                        ok = false;
                        break;
                    }
                }
            }

            if (ok) {
                const after_int: u8 = if (j < self.src.len) self.src[j] else 0;
                if (first_ch != '.' and after_int != '.' and after_int != 'e' and after_int != 'E' and after_int != '_' and after_int != 'n') {
                    self.i = j;
                    return Token.fromNumber(self.src[start..j], start, @floatFromInt(mantissa), false);
                }

                var frac_digits: i32 = 0;
                if (j < self.src.len and self.src[j] == '.') {
                    j += 1;
                    while (j < self.src.len) {
                        const ch = self.src[j];
                        if (ch < '0' or ch > '9') break;
                        if (frac_digits >= 1000) {
                            ok = false;
                            break;
                        }
                        if (mantissa == 0 and ch == '0') {
                            frac_digits += 1;
                            j += 1;
                        } else if (sig_digits < 15) {
                            mantissa = mantissa * 10 + (ch - '0');
                            sig_digits += 1;
                            frac_digits += 1;
                            j += 1;
                        } else {
                            ok = false;
                            break;
                        }
                    }
                }

                var exp_val: i32 = 0;
                if (ok and j < self.src.len and (self.src[j] == 'e' or self.src[j] == 'E')) {
                    j += 1;
                    var exp_neg = false;
                    if (j < self.src.len and (self.src[j] == '+' or self.src[j] == '-')) {
                        exp_neg = self.src[j] == '-';
                        j += 1;
                    }
                    const exp_start = j;
                    while (j < self.src.len) {
                        const ch = self.src[j];
                        if (ch < '0' or ch > '9') break;
                        if (exp_val >= 1000) {
                            ok = false;
                            break;
                        }
                        exp_val = exp_val * 10 + (ch - '0');
                        j += 1;
                    }
                    if (j == exp_start) {
                        ok = false;
                    } else if (exp_neg) {
                        exp_val = -exp_val;
                    }
                }

                if (ok) {
                    const tail: u8 = if (j < self.src.len) self.src[j] else 0;
                    if (tail != '_' and tail != 'n') {
                        const eff_exp = exp_val - frac_digits;
                        if (mantissa == 0) {
                            self.i = j;
                            return Token.fromNumber(self.src[start..j], start, 0.0, false);
                        } else if (eff_exp >= -22 and eff_exp <= 22) {
                            const f: f64 = @floatFromInt(mantissa);
                            const val: f64 = if (eff_exp == 0)
                                f
                            else if (eff_exp > 0)
                                f * clinger_pow10[@intCast(eff_exp)]
                            else
                                f / clinger_pow10[@intCast(-eff_exp)];
                            self.i = j;
                            return Token.fromNumber(self.src[start..j], start, val, false);
                        } else if (eff_exp > 22 and eff_exp <= 37) {
                            const extra: u32 = @intCast(eff_exp - 22);
                            if (sig_digits + extra <= 15) {
                                const f: f64 = @floatFromInt(mantissa);
                                const val: f64 = (f * clinger_pow10[extra]) * clinger_pow10[22];
                                self.i = j;
                                return Token.fromNumber(self.src[start..j], start, val, false);
                            }
                        }
                    }
                }
            }
        }
        const int_start = self.i;
        while (self.i < self.src.len and (std.ascii.isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
        const int_end = self.i;
        // ECMA-262 12.9.3 + B.1.1: a LegacyOctalIntegerLiteral (`0` followed
        // strictly by octal digits `0`-`7`) terminates before `.` or `e`/`E`
        // (so `012.toString()` accesses property `.toString` on `10`, while
        // `012.5` and `012e2` are SyntaxErrors). A NonOctalDecimalIntegerLiteral
        // containing `8` or `9` (e.g. `08.5`, `09e2`) still accepts `.` / `e`.
        const is_legacy_octal_int = blk: {
            if (int_end - int_start <= 1 or self.src[int_start] != '0') break :blk false;
            for (self.src[int_start..int_end]) |c| {
                if (c < '0' or c > '7') break :blk false;
            }
            break :blk true;
        };
        if (!is_legacy_octal_int) {
            if (self.peek() == '.') {
                self.i += 1;
                while (self.i < self.src.len and (std.ascii.isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
            }
            if (self.peek() == 'e' or self.peek() == 'E') {
                self.i += 1;
                if (self.peek() == '+' or self.peek() == '-') self.i += 1;
                while (self.i < self.src.len and (std.ascii.isDigit(self.src[self.i]) or self.src[self.i] == '_')) self.i += 1;
            }
        }
        // Decimal separators must sit between two decimal digits — `.`, `e`,
        // signs, and the `n` suffix are not digits, so e.g. `1_.5`, `1_e3`, `1_n`
        // are rejected. A `0`-prefixed legacy literal admits no separators at all.
        if (!separatorsValid(self.src[start..self.i], 10)) {
            const literal = self.src[start..self.i];
            const exponent = std.mem.indexOfAny(u8, literal, "eE");
            const reason: DiagnosticReason = if (exponent) |index| reason: {
                if (index != 0 and literal[index - 1] == '_') break :reason .numeric_identifier;
                var digit_index = index + 1;
                if (digit_index < literal.len and (literal[digit_index] == '+' or literal[digit_index] == '-')) digit_index += 1;
                break :reason if (digit_index >= literal.len or literal[digit_index] == '_') .missing_exponent_digits else .numeric_identifier;
            } else .numeric_identifier;
            return self.failAt(LexError.InvalidNumber, reason, start, start);
        }
        // Numeric separators are forbidden inside a leading-zero integer part
        // (LegacyOctalIntegerLiteral / NonOctalDecimalIntegerLiteral), while
        // sloppy NonOctalDecimal literals still allow separators in fraction
        // or exponent parts (`08.1_2`, `09e1_2`).
        if (self.src[start] == '0' and int_end - start > 1 and
            (std.ascii.isDigit(self.src[start + 1]) or self.src[start + 1] == '_') and
            std.mem.indexOfScalar(u8, self.src[start..int_end], '_') != null)
            return self.failAt(LexError.InvalidNumber, .numeric_identifier, start, start);
        if (self.peek() == 'n') {
            // `123n` — a decimal BigInt literal (no fraction/exponent allowed).
            if (std.mem.indexOfAny(u8, self.src[start..self.i], ".eE") != null)
                return self.failAt(LexError.InvalidNumber, .numeric_identifier, start, start);
            // The integer part may not have a leading zero: only `0n` is legal,
            // `00n`/`01n`/`08n`/`0123n` (legacy-octal-like or non-octal-decimal)
            // are SyntaxErrors in every mode.
            if (self.src[start] == '0' and self.i - start > 1)
                return self.failAt(LexError.InvalidNumber, .numeric_identifier, start, start);
            const digits = try stripSeparators(self.arena, self.src[start..self.i]);
            self.i += 1;
            if (std.fmt.parseInt(i128, digits, 10)) |bi| {
                return Token.fromBigInt(self.src[start..self.i], start, bi);
            } else |_| {
                return Token.fromBigIntText(self.src[start..self.i], start, canonicalDecimalDigits(digits));
            }
        }
        const cleaned = try stripSeparators(self.arena, self.src[start..self.i]);
        var n = std.fmt.parseFloat(f64, cleaned) catch
            return self.failAt(LexError.InvalidNumber, if (std.mem.indexOfAny(u8, cleaned, "eE") != null) .missing_exponent_digits else .numeric_identifier, start, start);
        // A leading `0` immediately followed by another digit is a legacy octal
        // (`0123`) or non-octal-decimal (`08`) literal — flagged for strict mode.
        const num_tok = self.src[start..self.i];
        const legacy = self.src[start] == '0' and start + 1 < self.src.len and std.ascii.isDigit(self.src[start + 1]);
        if (legacy) {
            // A LegacyOctalIntegerLiteral is `0` followed by only octal digits
            // (0-7) and has the octal value. A NonOctalDecimalIntegerLiteral
            // (e.g. `08`, `019` — a digit 8/9 appears) keeps its decimal value.
            var all_octal = true;
            for (num_tok) |c| if (c < '0' or c > '7') {
                all_octal = false;
                break;
            };
            if (all_octal) {
                n = try radixIntegerToF64(num_tok, 8);
            }
        }
        return Token.fromNumber(num_tok, start, n, legacy);
    }

    fn lexString(self: *Lexer) LexError!Token {
        const start = self.i;
        const quote = self.src[self.i];
        const content_start = self.i + 1;
        // A LegacyOctalEscapeSequence (`\1`..`\7`, `\0` followed by a digit) or a
        // NonOctalDecimalEscapeSequence (`\8`/`\9`) makes the literal a SyntaxError
        // in strict-mode code; flag it so the parser can reject it (mirrors the
        // numeric legacy-octal flag).
        var legacy = false;
        var decoded = false;
        var multiple_escapes = false;
        var first_escape_start: usize = undefined;
        var first_escape: DecodedEscape = undefined;
        var decoded_len: usize = 0;
        var cursor = content_start;
        var raw_start = content_start;
        const Vec = @Vector(16, u8);
        const quotes: Vec = @splat(quote);
        const slashes: Vec = @splat('\\');
        const lfs: Vec = @splat('\n');
        const crs: Vec = @splat('\r');
        while (cursor < self.src.len) {
            // Fast scalar scan for short strings (most JS strings are <= 12B);
            // avoids AArch64 NEON movemask emulation overhead on short literals.
            const scalar_limit = @min(cursor + 12, self.src.len);
            while (cursor < scalar_limit) : (cursor += 1) {
                const sc = self.src[cursor];
                if (sc == quote or sc == '\\' or sc == '\n' or sc == '\r') break;
            }
            if (cursor == scalar_limit) {
                while (cursor + 16 <= self.src.len) {
                    const chunk: Vec = self.src[cursor..][0..16].*;
                    const stop = (chunk == quotes) | (chunk == slashes) | (chunk == lfs) | (chunk == crs);
                    const mask: u16 = @bitCast(stop);
                    if (mask != 0) {
                        cursor += @ctz(mask);
                        break;
                    }
                    cursor += 16;
                }
            }
            if (cursor >= self.src.len) break;
            const ch = self.src[cursor];
            if (ch == quote) {
                const content_end = cursor;
                if (!decoded) {
                    self.i = content_end + 1;
                    return .{
                        .kind = .string,
                        .text = self.src[content_start..content_end],
                        .pos = start,
                        .legacy_octal = legacy,
                    };
                }

                decoded_len += content_end - raw_start;
                const text = try self.arena.alloc(u8, decoded_len);
                var out: usize = 0;
                if (!multiple_escapes) {
                    const prefix = self.src[content_start..first_escape_start];
                    std.mem.copyForwards(u8, text[out .. out + prefix.len], prefix);
                    out += prefix.len;
                    const bytes = first_escape.bytes[0..first_escape.len];
                    std.mem.copyForwards(u8, text[out .. out + bytes.len], bytes);
                    out += bytes.len;
                    const suffix = self.src[first_escape.next..content_end];
                    std.mem.copyForwards(u8, text[out .. out + suffix.len], suffix);
                    out += suffix.len;
                } else {
                    cursor = content_start;
                    while (cursor < content_end) {
                        const next_escape = std.mem.indexOfScalarPos(u8, self.src[0..content_end], cursor, '\\') orelse content_end;
                        const raw = self.src[cursor..next_escape];
                        std.mem.copyForwards(u8, text[out .. out + raw.len], raw);
                        out += raw.len;
                        if (next_escape == content_end) break;
                        const escape = decodeEscape(self.src, next_escape + 1);
                        const bytes = escape.bytes[0..escape.len];
                        std.mem.copyForwards(u8, text[out .. out + bytes.len], bytes);
                        out += bytes.len;
                        cursor = escape.next;
                    }
                }
                std.debug.assert(out == text.len);
                self.i = content_end + 1;
                return .{
                    .kind = .string,
                    .text = text,
                    .pos = start,
                    .legacy_octal = legacy,
                };
            }
            if (ch == '\\') {
                if (cursor + 1 >= self.src.len) {
                    self.i = cursor;
                    return self.fail(LexError.UnterminatedString, .unterminated_string_escape, start);
                }
                decoded_len += cursor - raw_start;
                const e = self.src[cursor + 1];
                if (e >= '1' and e <= '9') {
                    legacy = true;
                } else if (e == '0' and cursor + 2 < self.src.len and std.ascii.isDigit(self.src[cursor + 2])) {
                    legacy = true;
                }
                validateStringEscape(self.src, cursor + 1) catch |err| {
                    self.i = cursor;
                    const reason: DiagnosticReason = if (self.src[cursor + 1] == 'x')
                        .invalid_hex_string_escape
                    else
                        .invalid_unicode_string_escape;
                    return self.fail(err, reason, start);
                };
                const escape = decodeEscape(self.src, cursor + 1);
                if (!decoded) {
                    first_escape_start = cursor;
                    first_escape = escape;
                } else {
                    multiple_escapes = true;
                }
                decoded = true;
                decoded_len += escape.len;
                cursor = escape.next;
                raw_start = cursor;
            } else if (ch == '\n' or ch == '\r') {
                self.i = cursor;
                return self.fail(LexError.UnterminatedString, .unterminated_string, start);
            } else {
                cursor += 1;
            }
        }
        self.i = cursor;
        return self.fail(LexError.UnterminatedString, .unterminated_string, start);
    }

    /// Scan the first quasi of a template. Template substitutions remain in
    /// the ordinary token stream: TemplateHead is followed by normal tokens and
    /// the zero-depth closing `}` becomes TemplateMiddle or TemplateTail.
    fn lexTemplateStart(self: *Lexer) LexError!Token {
        const start = self.i;
        self.i += 1; // opening backtick
        return self.lexTemplateChunk(start, false);
    }

    /// Scan one raw quasi without entering its substitution. For a middle/tail
    /// chunk `self.i` is just after the substitution-closing `}`; for a
    /// no-substitution/head chunk it is just after the opening backtick.
    fn lexTemplateChunk(self: *Lexer, start: usize, continuation: bool) LexError!Token {
        const text_start = self.i;
        const Vec = @Vector(16, u8);
        const ticks: Vec = @splat('`');
        const slashes: Vec = @splat('\\');
        const dollars: Vec = @splat('$');
        while (self.i < self.src.len) {
            while (self.i + 16 <= self.src.len) {
                const chunk: Vec = self.src[self.i..][0..16].*;
                const stop = (chunk == ticks) | (chunk == slashes) | (chunk == dollars);
                const mask: u16 = @bitCast(stop);
                if (mask != 0) {
                    self.i += @ctz(mask);
                    break;
                }
                self.i += 16;
            }
            if (self.i >= self.src.len) break;
            const c = self.src[self.i];
            if (c == '`') {
                const text = self.src[text_start..self.i];
                self.i += 1;
                if (continuation) {
                    _ = self.template_brace_depths.pop();
                    return .{ .kind = .template_tail, .text = text, .pos = start };
                }
                return .{ .kind = .template_no_substitution, .text = text, .pos = start };
            }
            if (c == '\\') {
                // The escaped byte cannot introduce a delimiter. A trailing
                // backslash naturally advances to EOF and reports an
                // unterminated template below.
                self.i = @min(self.i + 2, self.src.len);
                continue;
            }
            if (c == '$' and self.peek2() == '{') {
                const text = self.src[text_start..self.i];
                self.i += 2;
                if (!continuation) try self.template_brace_depths.append(self.arena, 0);
                return .{
                    .kind = if (continuation) .template_middle else .template_head,
                    .text = text,
                    .pos = start,
                };
            }
            self.i += 1;
        }
        return self.fail(LexError.UnterminatedString, .unterminated_string, start);
    }

    fn lexTemplateContinuation(self: *Lexer) LexError!Token {
        const start = self.i;
        self.i += 1; // substitution-closing `}`
        return self.lexTemplateChunk(start, true);
    }

    /// Scan `/pattern/flags`. `text` is the pattern (between the slashes,
    /// escapes kept raw), `flags` the trailing flag chars.
    fn lexRegex(self: *Lexer) LexError!Token {
        const start = self.i;
        self.i += 1; // opening /
        const pat_start = self.i;
        var in_class = false;
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c == '\n' or c == '\r' or (c == 0xe2 and self.lineTerminatorLenAt(self.i) != null))
                return self.fail(LexError.UnterminatedString, .unterminated_string, start);
            if (c == '\\') {
                if (lineTerminatorLen(self.src, self.i + 1) != null)
                    return self.fail(LexError.UnterminatedString, .unterminated_string, start);
                self.i += 2;
                continue;
            }
            if (c == '[') {
                in_class = true;
            } else if (c == ']') {
                in_class = false;
            } else if (c == '/' and !in_class) {
                break;
            }
            self.i += 1;
        }
        if (self.i >= self.src.len)
            return self.fail(LexError.UnterminatedString, .unterminated_string, start);
        const pattern = self.src[pat_start..self.i];
        self.i += 1; // closing /
        const flags_start = self.i;
        while (self.i < self.src.len) {
            const c = self.src[self.i];
            if (c < 0x80) {
                if (isIdentPart(c)) {
                    self.i += 1;
                    continue;
                }
                if (c == '\\' and self.peek2() == 'u') {
                    // ECMA-262 12.9.5 / 13.2.7.1: `\u` escapes after the closing
                    // slash belong to RegularExpressionFlags and must be rejected
                    // as invalid flags rather than split into a separate token.
                    self.i = self.rawEscapedIdentifierEnd(self.i);
                    break;
                }
                break;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch break;
            if (self.i + len > self.src.len) break;
            const cp = std.unicode.utf8Decode(self.src[self.i .. self.i + len]) catch break;
            if (!isIdContinueCp(cp)) break;
            self.i += len;
        }
        return Token.fromRegex(pattern, self.src[flags_start..self.i], start);
    }
};

fn tok(kind: TokenKind, text: []const u8, pos: usize) Token {
    return .{ .kind = kind, .text = text, .pos = pos };
}

pub fn lineTerminatorLen(src: []const u8, idx: usize) ?usize {
    if (idx >= src.len) return null;
    return switch (src[idx]) {
        '\n' => 1,
        '\r' => if (idx + 1 < src.len and src[idx + 1] == '\n') 2 else 1,
        0xe2 => if (idx + 2 < src.len and src[idx + 1] == 0x80 and (src[idx + 2] == 0xa8 or src[idx + 2] == 0xa9)) 3 else null,
        else => null,
    };
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub const DecodedEscape = struct {
    bytes: [4]u8 = undefined,
    len: u3,
    next: usize,
};

fn decodedByte(byte: u8, next: usize) DecodedEscape {
    var result: DecodedEscape = .{ .len = 1, .next = next };
    result.bytes[0] = byte;
    return result;
}

/// Encode one code point without allocating. Lone surrogates are emitted as
/// WTF-8 so JavaScript strings preserve unmatched UTF-16 code units.
fn decodedCodePoint(cp: u21, next: usize) DecodedEscape {
    var result: DecodedEscape = .{ .len = undefined, .next = next };
    // A codepoint past the Unicode maximum only reaches here from a `\u{…}` escape
    // whose value overflows 0x10FFFF. That is always an invalid escape — a
    // SyntaxError in a string (rejected before this runs) and a discarded
    // (cooked=undefined) quasi in a tagged template — so emit U+FFFD rather than
    // feed the out-of-range scalar to utf8Encode, which panics. (Fixes a crash on
    // ``\u{110000}`` in a tagged template.)
    if (cp > 0x10FFFF) {
        result.bytes[0..3].* = "\u{FFFD}".*;
        result.len = 3;
        return result;
    }
    result.len = std.unicode.utf8Encode(cp, &result.bytes) catch wtf8: {
        result.bytes[0] = @intCast(0xE0 | (cp >> 12));
        result.bytes[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        result.bytes[2] = @intCast(0x80 | (cp & 0x3F));
        break :wtf8 3;
    };
    return result;
}

fn parseUnicodeEscape(src: []const u8, after_u: usize) ?struct { cp: u32, next: usize } {
    if (after_u < src.len and src[after_u] == '{') {
        // `\u{ HHHH }` — variable-length, up to 0x10FFFF.
        var j = after_u + 1;
        var cp: u32 = 0;
        var any = false;
        while (j < src.len and src[j] != '}') : (j += 1) {
            const h = hexVal(src[j]) orelse return null;
            if (cp <= 0x10FFFF) cp = cp * 16 + h;
            any = true;
        }
        if (any and j < src.len and src[j] == '}') {
            return .{ .cp = cp, .next = j + 1 };
        }
        return null;
    }
    if (after_u + 3 < src.len) {
        // `\uHHHH` — exactly four hex digits.
        const a = hexVal(src[after_u]) orelse return null;
        const b = hexVal(src[after_u + 1]) orelse return null;
        const c = hexVal(src[after_u + 2]) orelse return null;
        const d = hexVal(src[after_u + 3]) orelse return null;
        const cp = (@as(u32, a) << 12) | (@as(u32, b) << 8) | (@as(u32, c) << 4) | d;
        return .{ .cp = cp, .next = after_u + 4 };
    }
    return null;
}

/// Decode one escape into fixed storage. `src[i]` is the character immediately
/// after the backslash. Malformed hex/unicode escapes degrade to their literal
/// leading character for tagged-template cooking; strings validate them first.
pub fn decodeEscape(src: []const u8, i: usize) DecodedEscape {
    const e = src[i];
    if (lineTerminatorLen(src, i)) |len| return .{ .len = 0, .next = i + len };
    switch (e) {
        'n' => return decodedByte('\n', i + 1),
        't' => return decodedByte('\t', i + 1),
        'r' => return decodedByte('\r', i + 1),
        'b' => return decodedByte(8, i + 1),
        'f' => return decodedByte(12, i + 1),
        'v' => return decodedByte(11, i + 1),
        '0'...'7' => {
            // LegacyOctalEscapeSequence (Annex B.1.2): 1-3 octal digits with
            // value ≤ 0o377 (255). A leading 0-3 admits up to two more octal
            // digits; a leading 4-7 admits one more. (`\0` not followed by an
            // octal digit is the non-legacy NUL escape — value 0, zero extra
            // digits — and falls out of the same loop.)
            var val: u21 = @as(u21, e - '0');
            var j = i + 1;
            const max_more: usize = if (e <= '3') 2 else 1;
            var taken: usize = 0;
            while (taken < max_more and j < src.len and src[j] >= '0' and src[j] <= '7') : (taken += 1) {
                val = val * 8 + @as(u21, src[j] - '0');
                j += 1;
            }
            return decodedCodePoint(val, j);
        },
        'x' => {
            if (i + 2 < src.len) {
                if (hexVal(src[i + 1])) |hi| if (hexVal(src[i + 2])) |lo| {
                    return decodedCodePoint(@as(u21, hi) * 16 + lo, i + 3);
                };
            }
            return decodedByte('x', i + 1);
        },
        'u' => {
            if (parseUnicodeEscape(src, i + 1)) |first| {
                if (first.cp > 0x10FFFF) {
                    return decodedCodePoint(0x110000, first.next);
                }
                const cp: u21 = @intCast(first.cp);
                // Merge adjacent WTF-8 high + low surrogate escapes across
                // `\uHHHH`, `\u{...}`, and intervening line continuations so
                // strings uphold the WTF-8 surrogate-pair merging invariant.
                if (cp >= 0xD800 and cp <= 0xDBFF) {
                    var look = first.next;
                    while (look + 1 < src.len and src[look] == '\\') {
                        if (lineTerminatorLen(src, look + 1)) |lt_len| {
                            look += 1 + lt_len;
                            continue;
                        }
                        break;
                    }
                    if (look + 1 < src.len and src[look] == '\\' and src[look + 1] == 'u') {
                        if (parseUnicodeEscape(src, look + 2)) |second| {
                            if (second.cp >= 0xDC00 and second.cp <= 0xDFFF) {
                                const lo: u21 = @intCast(second.cp);
                                const full: u21 = 0x10000 + (((cp - 0xD800) << 10) | (lo - 0xDC00));
                                return decodedCodePoint(full, second.next);
                            }
                        }
                    }
                }
                return decodedCodePoint(cp, first.next);
            }
            return decodedByte('u', i + 1);
        },
        else => {
            // `\\ \` \$ \" \'` and any NonEscapeCharacter → the character itself.
            return decodedByte(e, i + 1);
        },
    }
}

/// Decode one escape sequence and append its bytes to `buf`. Shared by the
/// template-literal parser; string literals use the same fixed decoder for an
/// exact-length validation pass followed by one allocation and fill pass.
pub fn appendEscape(arena: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), src: []const u8, i: usize) std.mem.Allocator.Error!usize {
    const escape = decodeEscape(src, i);
    try buf.appendSlice(arena, escape.bytes[0..escape.len]);
    return escape.next;
}

/// Reject the malformed `\x`/`\u` escape sequences that are an early SyntaxError
/// in a *string* literal (12.9.4.1): `\x` not followed by two hex digits, `\u`
/// not followed by four hex digits or a `\u{ H+ }` with 1..0x10FFFF. These are
/// tolerated (yielding an `undefined` cooked value) in template literals, so
/// this runs only from `lexString`, never from `appendEscape`. Lone surrogates
/// (`\uD800`) remain valid. `i` indexes the character right after the backslash.
fn validateStringEscape(src: []const u8, i: usize) LexError!void {
    if (i >= src.len) return;
    switch (src[i]) {
        'x' => {
            if (i + 2 >= src.len or hexVal(src[i + 1]) == null or hexVal(src[i + 2]) == null)
                return LexError.UnexpectedCharacter;
        },
        'u' => {
            if (i + 1 < src.len and src[i + 1] == '{') {
                var j = i + 2;
                var cp: u32 = 0;
                var any = false;
                while (j < src.len and src[j] != '}') : (j += 1) {
                    const h = hexVal(src[j]) orelse return LexError.UnexpectedCharacter;
                    cp = cp * 16 + h;
                    any = true;
                    if (cp > 0x10FFFF) return LexError.UnexpectedCharacter;
                }
                if (!any) return LexError.UnexpectedCharacter; // `\u{}`
                if (j >= src.len or src[j] != '}') return LexError.UnexpectedCharacter; // unterminated
            } else if (i + 4 >= src.len or hexVal(src[i + 1]) == null or hexVal(src[i + 2]) == null or
                hexVal(src[i + 3]) == null or hexVal(src[i + 4]) == null)
            {
                return LexError.UnexpectedCharacter;
            }
        },
        else => {},
    }
}

fn isRadixDigit(c: u8, radix: u8) bool {
    const v: u8 = switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => return false,
    };
    return v < radix;
}

/// A numeric separator `_` is legal only *between* two digits of the literal's
/// radix — never leading/trailing, doubled (`1__0`), adjacent to the radix
/// prefix (`0x_1`), or next to a `.`/`e`/sign/`n` (those aren't radix digits).
fn separatorsValid(s: []const u8, radix: u8) bool {
    for (s, 0..) |c, i| {
        if (c != '_') continue;
        if (i == 0 or i + 1 >= s.len) return false;
        if (!isRadixDigit(s[i - 1], radix) or !isRadixDigit(s[i + 1], radix)) return false;
    }
    return true;
}

/// Strip `_` numeric separators, trimming a trailing BigInt `n` too. Returns a
/// slice safe to hand to `parseInt`/`parseFloat`.
fn stripSeparators(arena: std.mem.Allocator, s: []const u8) LexError![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '_') == null and (s.len == 0 or s[s.len - 1] != 'n')) return s;
    const end = if (s.len != 0 and s[s.len - 1] == 'n') s.len - 1 else s.len;
    var separator_count: usize = 0;
    for (s[0..end]) |c| separator_count += @intFromBool(c == '_');
    const normalized = try arena.alloc(u8, end - separator_count);
    var out: usize = 0;
    for (s[0..end]) |c| {
        if (c == '_') continue;
        normalized[out] = c;
        out += 1;
    }
    std.debug.assert(out == normalized.len);
    return normalized;
}

fn canonicalDecimalDigits(digits: []const u8) []const u8 {
    var i: usize = 0;
    while (i < digits.len and digits[i] == '0') i += 1;
    if (i == digits.len) return "0";
    // Decimal literal validation already owns the lifetime: plain digits point
    // into immutable source and separated digits point into the parser arena's
    // exact normalized allocation. Canonicalization needs only a subslice.
    return digits[i..];
}

/// Convert an arbitrarily wide binary/octal/hex integer literal directly to
/// binary64. These radices are powers of two, so retaining the leading 53 bits
/// plus guard/sticky state gives exact round-to-nearest, ties-to-even without a
/// temporary bigint or decimal string.
fn radixIntegerToF64(digits: []const u8, radix: u8) LexError!f64 {
    const bits_per_digit: usize = switch (radix) {
        2 => 1,
        8 => 3,
        16 => 4,
        else => return LexError.InvalidNumber,
    };
    var first: usize = 0;
    while (first < digits.len and digits[first] == '0') first += 1;
    if (first == digits.len) return 0;

    const first_value = std.fmt.charToDigit(digits[first], radix) catch return LexError.InvalidNumber;
    const first_bits: usize = if (first_value >= 8)
        4
    else if (first_value >= 4)
        3
    else if (first_value >= 2)
        2
    else
        1;
    const trailing_bits = std.math.mul(usize, digits.len - first - 1, bits_per_digit) catch return LexError.OutOfMemory;
    const bit_length = std.math.add(usize, first_bits, trailing_bits) catch return LexError.OutOfMemory;
    if (bit_length > 1024) return std.math.inf(f64);

    var leading: u64 = 0;
    var consumed: usize = 0;
    var guard = false;
    var sticky = false;
    for (digits[first..], 0..) |digit, digit_index| {
        const value = std.fmt.charToDigit(digit, radix) catch return LexError.InvalidNumber;
        const width = if (digit_index == 0) first_bits else bits_per_digit;
        var remaining = width;
        while (remaining != 0) {
            remaining -= 1;
            const bit = (value >> @intCast(remaining)) & 1;
            if (consumed < 53) {
                leading = (leading << 1) | bit;
            } else if (consumed == 53) {
                guard = bit != 0;
            } else {
                sticky = sticky or bit != 0;
            }
            consumed += 1;
        }
    }
    std.debug.assert(consumed == bit_length);
    if (bit_length <= 53) return @floatFromInt(leading);

    if (guard and (sticky or (leading & 1) != 0)) leading += 1;
    var exponent = bit_length - 1;
    if (leading == (@as(u64, 1) << 53)) {
        leading >>= 1;
        exponent += 1;
    }
    if (exponent > 1023) return std.math.inf(f64);

    const fraction_mask = (@as(u64, 1) << 52) - 1;
    const bits = (@as(u64, @intCast(exponent + 1023)) << 52) | (leading & fraction_mask);
    return @bitCast(bits);
}

fn radixDigitsToDecimal(arena: std.mem.Allocator, digits: []const u8, radix: u8) LexError![]const u8 {
    var first: usize = 0;
    while (first < digits.len and digits[first] == '0') first += 1;
    if (first == digits.len) return "0";
    const significant = digits[first..];

    const bits_per_digit: usize = switch (radix) {
        2 => 1,
        8 => 3,
        16 => 4,
        else => return LexError.InvalidNumber,
    };
    const chunk_digits: usize = switch (radix) {
        2 => 29,
        8 => 9,
        16 => 7,
        else => unreachable,
    };
    // A base-1e9 limb carries fewer than 30 bits. Dividing the input bit
    // ceiling by 29 intentionally rounds capacity upward without floats.
    const bit_count = std.math.mul(usize, significant.len, bits_per_digit) catch return LexError.OutOfMemory;
    const limb_capacity = std.math.add(usize, bit_count, 28) catch return LexError.OutOfMemory;
    const limbs = try arena.alloc(u32, @max(@as(usize, 1), limb_capacity / 29));
    limbs[0] = 0;
    var used: usize = 1;

    var offset: usize = 0;
    while (offset < significant.len) {
        const remaining = significant.len - offset;
        const take = if (offset == 0 and remaining % chunk_digits != 0) remaining % chunk_digits else @min(chunk_digits, remaining);
        var chunk: u32 = 0;
        var multiplier: u32 = 1;
        for (significant[offset .. offset + take]) |c| {
            const digit = std.fmt.charToDigit(c, radix) catch return LexError.InvalidNumber;
            chunk = chunk * radix + digit;
            multiplier *= radix;
        }
        var carry: u64 = chunk;
        for (limbs[0..used]) |*limb| {
            const value = @as(u64, limb.*) * multiplier + carry;
            limb.* = @intCast(value % 1_000_000_000);
            carry = value / 1_000_000_000;
        }
        while (carry != 0) {
            std.debug.assert(used < limbs.len);
            limbs[used] = @intCast(carry % 1_000_000_000);
            used += 1;
            carry /= 1_000_000_000;
        }
        offset += take;
    }

    const high = limbs[used - 1];
    var high_digits: usize = 1;
    var high_tail = high;
    while (high_tail >= 10) : (high_tail /= 10) high_digits += 1;
    const tail_digits = std.math.mul(usize, used - 1, 9) catch return LexError.OutOfMemory;
    const output_len = std.math.add(usize, high_digits, tail_digits) catch return LexError.OutOfMemory;
    const out = try arena.alloc(u8, output_len);

    var write = high_digits;
    var high_value = high;
    while (write != 0) {
        write -= 1;
        out[write] = '0' + @as(u8, @intCast(high_value % 10));
        high_value /= 10;
    }
    var limb_index = used - 1;
    write = high_digits;
    while (limb_index != 0) {
        limb_index -= 1;
        var value = limbs[limb_index];
        var end = write + 9;
        while (end != write) {
            end -= 1;
            out[end] = '0' + @as(u8, @intCast(value % 10));
            value /= 10;
        }
        write += 9;
    }
    std.debug.assert(write == out.len);
    return out;
}

/// Keywords after which a `/` begins a regex (they expect an operand).
/// Whether a `{` following a token of kind `prev_kind` begins an object literal
/// (expression position) rather than a block. Used only to disambiguate a later
/// `}`-then-`/`; an imperfect heuristic is fine since it only affects regex-vs-
/// division at a `}`.
fn bracePosIsObject(prev_kind: TokenKind, prev_keyword: Keyword) bool {
    return switch (prev_kind) {
        .lparen,
        .lbracket,
        .comma,
        .colon,
        .question,
        .assign,
        .plus_eq,
        .minus_eq,
        .star_eq,
        .slash_eq,
        .percent_eq,
        .star_star_eq,
        .shl_eq,
        .shr_eq,
        .ushr_eq,
        .amp_eq,
        .pipe_eq,
        .caret_eq,
        .amp_amp_eq,
        .pipe_pipe_eq,
        .qq_eq,
        .plus,
        .minus,
        .star,
        .star_star,
        .slash,
        .percent,
        .eq,
        .eq_strict,
        .neq,
        .neq_strict,
        .lt,
        .le,
        .gt,
        .ge,
        .bang,
        .tilde,
        .amp,
        .pipe,
        .caret,
        .amp_amp,
        .pipe_pipe,
        .qq,
        .shl,
        .shr,
        .ushr,
        => true,
        // Expression-introducing keywords (but NOT do/else/case, which introduce
        // a statement/clause body; `default` directly before `{` is always
        // `export default { ... }`, as `switch` uses `default:`).
        .identifier => switch (prev_keyword) {
            .@"return", .typeof, .instanceof, .in, .new, .delete, .void, .throw, .yield, .await, .default => true,
            else => false,
        },
        else => false,
    };
}

fn functionExprAllowed(prev_kind: TokenKind, prev_keyword: Keyword) bool {
    return switch (prev_kind) {
        .lparen,
        .lbracket,
        .comma,
        .colon,
        .question,
        .assign,
        .plus_eq,
        .minus_eq,
        .star_eq,
        .slash_eq,
        .percent_eq,
        .star_star_eq,
        .shl_eq,
        .shr_eq,
        .ushr_eq,
        .amp_eq,
        .pipe_eq,
        .caret_eq,
        .amp_amp_eq,
        .pipe_pipe_eq,
        .qq_eq,
        .plus,
        .minus,
        .star,
        .star_star,
        .slash,
        .percent,
        .eq,
        .eq_strict,
        .neq,
        .neq_strict,
        .lt,
        .le,
        .gt,
        .ge,
        .bang,
        .tilde,
        .amp,
        .pipe,
        .caret,
        .amp_amp,
        .pipe_pipe,
        .qq,
        .shl,
        .shr,
        .ushr,
        => true,
        .identifier => isOperandKeywordTag(prev_keyword),
        else => false,
    };
}

fn tokenEndsExpression(
    kind: TokenKind,
    keyword: Keyword,
    identifier_context: u8,
    rbrace_is_object: bool,
    rparen_is_control: bool,
) bool {
    return switch (kind) {
        .number,
        .string,
        .template_no_substitution,
        .template_tail,
        .regex,
        .private_name,
        .rbracket,
        => true,
        .rparen => !rparen_is_control,
        .rbrace => rbrace_is_object,
        .identifier => (identifier_context & identifier_expression_flags) != 0 or
            !isOperandKeywordTag(keyword),
        else => false,
    };
}

fn controlHeadBeforeParen(
    prev_kind: TokenKind,
    prev_keyword: Keyword,
    prev_identifier_context: u8,
) bool {
    if (prev_kind != .identifier or
        (prev_identifier_context & identifier_expression_flags) != 0) return false;
    return switch (prev_keyword) {
        .@"if", .@"while", .@"for", .with => true,
        .await => (prev_identifier_context & identifier_for_await) != 0,
        else => false,
    };
}

pub inline fn isOperandKeywordTag(kw: Keyword) bool {
    return switch (kw) {
        .@"return",
        .typeof,
        .instanceof,
        .in,
        .new,
        .delete,
        .void,
        .throw,
        .case,
        .do,
        .@"else",
        .default,
        .yield,
        .await,
        => true,
        else => false,
    };
}

pub fn isOperandKeyword(text: []const u8) bool {
    return isOperandKeywordTag(classifyKeyword(text));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "lexer tokenizes arithmetic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init(arena.allocator(), "1 + 2 * 3");
    try std.testing.expectEqual(@as(f64, 1), (try lx.next()).numberValue());
    try std.testing.expectEqual(TokenKind.plus, (try lx.next()).kind);
    try std.testing.expectEqual(@as(f64, 2), (try lx.next()).numberValue());
    try std.testing.expectEqual(TokenKind.star, (try lx.next()).kind);
    try std.testing.expectEqual(@as(f64, 3), (try lx.next()).numberValue());
    try std.testing.expectEqual(TokenKind.eof, (try lx.next()).kind);
}

test "lexer distinguishes update division property names and control-head regex" {
    const cases = [_]struct {
        source: []const u8,
        expected: []const TokenKind,
    }{
        .{ .source = "i++ / 2", .expected = &.{ .identifier, .plus_plus, .slash, .number, .eof } },
        .{ .source = "t--/2", .expected = &.{ .identifier, .minus_minus, .slash, .number, .eof } },
        .{ .source = "i/*same line*/++ / 2", .expected = &.{ .identifier, .plus_plus, .slash, .number, .eof } },
        .{ .source = "++/a/g.lastIndex", .expected = &.{ .plus_plus, .regex, .dot, .identifier, .eof } },
        .{ .source = "i\n++/a/g.lastIndex", .expected = &.{ .identifier, .plus_plus, .regex, .dot, .identifier, .eof } },
        .{ .source = "i/*\n*/++/a/g.lastIndex", .expected = &.{ .identifier, .plus_plus, .regex, .dot, .identifier, .eof } },
        .{ .source = "i\u{2028}++/a/g.lastIndex", .expected = &.{ .identifier, .plus_plus, .regex, .dot, .identifier, .eof } },
        .{ .source = "o.default / 2", .expected = &.{ .identifier, .dot, .identifier, .slash, .number, .eof } },
        .{ .source = "o.\\u0064efault / 2", .expected = &.{ .identifier, .dot, .identifier, .slash, .number, .eof } },
        .{ .source = "o?.return / 2", .expected = &.{ .identifier, .question_dot, .identifier, .slash, .number, .eof } },
        .{ .source = "if (f((1))) /}/.source", .expected = &.{ .identifier, .lparen, .identifier, .lparen, .lparen, .number, .rparen, .rparen, .rparen, .regex, .dot, .identifier, .eof } },
        .{ .source = "while (i++ < 1) /\"/.source", .expected = &.{ .identifier, .lparen, .identifier, .plus_plus, .lt, .number, .rparen, .regex, .dot, .identifier, .eof } },
        .{ .source = "do {} while (0) /x/.source", .expected = &.{ .identifier, .lbrace, .rbrace, .identifier, .lparen, .number, .rparen, .regex, .dot, .identifier, .eof } },
        .{ .source = "with ({}) /x/.source", .expected = &.{ .identifier, .lparen, .lbrace, .rbrace, .rparen, .regex, .dot, .identifier, .eof } },
        .{ .source = "for await (x of y) /}/.source", .expected = &.{ .identifier, .identifier, .lparen, .identifier, .identifier, .identifier, .rparen, .regex, .dot, .identifier, .eof } },
        .{ .source = "f(1) / 2", .expected = &.{ .identifier, .lparen, .number, .rparen, .slash, .number, .eof } },
        .{ .source = "if (1) ++/a/g.lastIndex", .expected = &.{ .identifier, .lparen, .number, .rparen, .plus_plus, .regex, .dot, .identifier, .eof } },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), case.source);
        for (case.expected) |expected| try std.testing.expectEqual(expected, (try lx.next()).kind);
    }
}

test "lexer restores an outer control head after a nested control head" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lexer = Lexer.init(
        arena.allocator(),
        "if ((function(){ if (1) /}/.test('}') })()) /\"/.test('\\\"')",
    );
    var regex_count: usize = 0;
    while (true) {
        const token = try lexer.next();
        if (token.kind == .regex) regex_count += 1;
        if (token.kind == .eof) break;
    }
    try std.testing.expectEqual(@as(usize, 2), regex_count);
}

test "lexer normalizes numeric separators in one exact allocation" {
    const separated = "100_000_000_123";
    var measured = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const normalized = try stripSeparators(measured.allocator(), separated);
    defer measured.allocator().free(normalized);
    try std.testing.expectEqualStrings("100000000123", normalized);
    try std.testing.expectEqual(@as(usize, 1), measured.alloc_index);
    try std.testing.expectEqual(normalized.len, measured.allocated_bytes);

    const plain = "100000000123";
    var no_memory: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    const borrowed = try stripSeparators(fixed.allocator(), plain);
    try std.testing.expectEqual(@intFromPtr(plain.ptr), @intFromPtr(borrowed.ptr));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, stripSeparators(failing.allocator(), separated));
}

test "lexer preserves numeric separator values forms and source offsets" {
    const numbers = [_]struct { source: []const u8, expected: f64 }{
        .{ .source = "1_000_000", .expected = 1_000_000 },
        .{ .source = "1_2.3_4", .expected = 12.34 },
        .{ .source = "1_2.5e1_0", .expected = 125_000_000_000 },
        .{ .source = "0b1010_0101", .expected = 165 },
        .{ .source = "0o7_7_7", .expected = 511 },
        .{ .source = "0xFF_FF", .expected = 65_535 },
    };
    for (numbers) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), case.source);
        const token = try lexer.next();
        try std.testing.expectEqual(TokenKind.number, token.kind);
        try std.testing.expectEqual(case.expected, token.numberValue());
        try std.testing.expectEqualStrings(case.source, token.text);
        try std.testing.expectEqual(@as(usize, 0), token.pos);
        try std.testing.expectEqual(case.source.len, token.end);
    }

    var bigint_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer bigint_arena.deinit();
    var small_bigint = Lexer.init(bigint_arena.allocator(), "123_456n");
    const small = try small_bigint.next();
    try std.testing.expect(small.is_bigint);
    try std.testing.expectEqual(@as(i128, 123_456), small.bigintValue());

    const large_source = "340_282_366_920_938_463_463_374_607_431_768_211_456n";
    var large_bigint = Lexer.init(bigint_arena.allocator(), large_source);
    const large = try large_bigint.next();
    try std.testing.expect(large.is_bigint);
    try std.testing.expectEqualStrings("340282366920938463463374607431768211456", large.bigintText().?);
    try std.testing.expectEqualStrings(large_source, large.text);
    try std.testing.expectEqual(large_source.len, large.end);

    const invalid = [_][]const u8{
        "1__0",
        "1_",
        "0x_1",
        "0b1_",
        "1_.0",
        "1._0",
        "1e_1",
        "1e1_",
        "1_n",
    };
    for (invalid) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        try std.testing.expectError(LexError.InvalidNumber, lexer.next());
    }

    const wide_radix = "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    var wide_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer wide_arena.deinit();
    var wide_lexer = Lexer.init(wide_arena.allocator(), wide_radix);
    const wide = try wide_lexer.next();
    try std.testing.expectEqual(TokenKind.number, wide.kind);
    try std.testing.expect(std.math.isFinite(wide.numberValue()));
    try std.testing.expect(wide.numberValue() > @as(f64, @floatFromInt(std.math.maxInt(u128))));
    try std.testing.expectEqual(@as(u64, 0x51f0000000000000), @as(u64, @bitCast(wide.numberValue())));
    try std.testing.expectEqualStrings(wide_radix, wide.text);

    const rounded_source = "0b100011100010011101010100100111101101001011100001110101001101110101110111101011110011111101111100011110000000010111100000110010100";
    var rounded_lexer = Lexer.init(wide_arena.allocator(), rounded_source);
    const rounded = try rounded_lexer.next();
    try std.testing.expectEqual(@as(u64, 0x47f1c4ea93da5c3b), @as(u64, @bitCast(rounded.numberValue())));
}

test "lexer borrows canonical oversized decimal BigInt digits" {
    const plain = "340282366920938463463374607431768211456n";
    var no_memory: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    var plain_lexer = Lexer.init(fixed.allocator(), plain);
    const plain_token = try plain_lexer.next();
    try std.testing.expect(plain_token.is_bigint);
    try std.testing.expectEqualStrings(plain[0 .. plain.len - 1], plain_token.bigintText().?);
    try std.testing.expectEqual(@intFromPtr(plain.ptr), @intFromPtr(plain_token.bigintText().?.ptr));

    const separated = "340_282_366_920_938_463_463_374_607_431_768_211_456n";
    var measured = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var separated_lexer = Lexer.init(measured.allocator(), separated);
    const separated_token = try separated_lexer.next();
    defer measured.allocator().free(separated_token.bigintText().?);
    try std.testing.expectEqualStrings(plain[0 .. plain.len - 1], separated_token.bigintText().?);
    try std.testing.expectEqual(@as(usize, 1), measured.alloc_index);
    try std.testing.expectEqual(separated_token.bigintText().?.len, measured.allocated_bytes);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var failing_lexer = Lexer.init(failing.allocator(), separated);
    try std.testing.expectError(error.OutOfMemory, failing_lexer.next());
}

test "lexer converts oversized radix BigInts through bounded exact storage" {
    const expected = "340282366920938463463374607431768211456";
    const cases = [_][]const u8{
        "0x100000000000000000000000000000000n",
        "0X100000000000000000000000000000000n",
        "0x000100000000000000000000000000000000n",
        "0x1_0000_0000_0000_0000_0000_0000_0000_0000n",
        "0o4000000000000000000000000000000000000000000n",
        "0b100000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000n",
    };
    for (cases) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        const token = try lexer.next();
        try std.testing.expect(token.is_bigint);
        try std.testing.expectEqualStrings(expected, token.bigintText().?);
        try std.testing.expectEqualStrings(source, token.text);
        try std.testing.expectEqual(@as(usize, 0), token.pos);
        try std.testing.expectEqual(source.len, token.end);
    }

    var small_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer small_arena.deinit();
    var small_lexer = Lexer.init(small_arena.allocator(), "0xFFn");
    const small = try small_lexer.next();
    try std.testing.expectEqual(@as(i128, 255), small.bigintValue());
    try std.testing.expectEqual(@as(?[]const u8, null), small.bigintText());

    const wide = "ffffffffffffffffffffffffffffffff";
    var measured_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer measured_arena.deinit();
    var measured = std.testing.FailingAllocator.init(measured_arena.allocator(), .{});
    const decimal = try radixDigitsToDecimal(measured.allocator(), wide, 16);
    try std.testing.expectEqualStrings("340282366920938463463374607431768211455", decimal);
    try std.testing.expectEqual(@as(usize, 2), measured.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), measured.resize_index);
    try std.testing.expectEqual(decimal.len + 5 * @sizeOf(u32), measured.allocated_bytes);

    var scratch_failure = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, radixDigitsToDecimal(scratch_failure.allocator(), wide, 16));
    var failure_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer failure_arena.deinit();
    var output_failure = std.testing.FailingAllocator.init(failure_arena.allocator(), .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, radixDigitsToDecimal(output_failure.allocator(), wide, 16));
}

test "radix BigInt decimal conversion matches independent chunk boundaries" {
    const lengths = [_]usize{ 1, 2, 7, 8, 9, 28, 29, 30, 127, 256 };
    for ([_]u8{ 2, 8, 16 }) |radix| {
        for (lengths) |len| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const digits = try arena.allocator().alloc(u8, len);
            for (digits, 0..) |*digit, index| {
                const value: u8 = if (index < 2) 0 else @intCast((index *% 11 +% len) % radix);
                digit.* = if (value < 10)
                    '0' + value
                else if (index % 2 == 0)
                    'a' + value - 10
                else
                    'A' + value - 10;
            }

            var oracle = try std.math.big.int.Managed.init(std.testing.allocator);
            defer oracle.deinit();
            try oracle.setString(radix, digits);
            const expected = try oracle.toString(std.testing.allocator, 10, .lower);
            defer std.testing.allocator.free(expected);

            const actual = try radixDigitsToDecimal(arena.allocator(), digits, radix);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}

test "lexer borrows ordinary identifiers and owns escaped decoding" {
    const ordinary_source = "ordinary_π";
    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    var ordinary = Lexer.init(failing.allocator(), ordinary_source);
    const borrowed = try ordinary.next();
    try std.testing.expectEqual(TokenKind.identifier, borrowed.kind);
    try std.testing.expectEqualStrings(ordinary_source, borrowed.text);
    try std.testing.expectEqual(@intFromPtr(ordinary_source.ptr), @intFromPtr(borrowed.text.ptr));
    try std.testing.expect(!borrowed.escaped_identifier);

    var escaped_oom = Lexer.init(failing.allocator(), "paramet\\u0065r");
    try std.testing.expectError(error.OutOfMemory, escaped_oom.next());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const escaped_source = "paramet\\u0065r\\u{3c0}";
    var escaped = Lexer.init(arena.allocator(), escaped_source);
    const decoded = try escaped.next();
    try std.testing.expectEqual(TokenKind.identifier, decoded.kind);
    try std.testing.expectEqualStrings("parameterπ", decoded.text);
    try std.testing.expect(decoded.escaped_identifier);
    try std.testing.expectEqual(@as(usize, 0), decoded.pos);
    try std.testing.expectEqual(escaped_source.len, decoded.end);
    try std.testing.expect(@intFromPtr(escaped_source.ptr) != @intFromPtr(decoded.text.ptr));

    const private_source = "#plain_π";
    var private_borrowed = Lexer.init(failing.allocator(), private_source);
    const plain_private_name = try private_borrowed.next();
    try std.testing.expectEqual(TokenKind.private_name, plain_private_name.kind);
    try std.testing.expectEqualStrings(private_source, plain_private_name.text);
    try std.testing.expectEqual(@intFromPtr(private_source.ptr), @intFromPtr(plain_private_name.text.ptr));
    try std.testing.expectEqual(@as(usize, 0), plain_private_name.pos);
    try std.testing.expectEqual(private_source.len, plain_private_name.end);

    var private_oom = Lexer.init(failing.allocator(), "#priv\\u0061te");
    try std.testing.expectError(error.OutOfMemory, private_oom.next());

    const escaped_private_source = "#priv\\u0061te";
    var private = Lexer.init(arena.allocator(), escaped_private_source);
    const private_name = try private.next();
    try std.testing.expectEqual(TokenKind.private_name, private_name.kind);
    try std.testing.expectEqualStrings("#private", private_name.text);
    try std.testing.expect(@intFromPtr(escaped_private_source.ptr) != @intFromPtr(private_name.text.ptr));
    try std.testing.expectEqual(@as(usize, 0), private_name.pos);
    try std.testing.expectEqual(escaped_private_source.len, private_name.end);

    var measured_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer measured_arena.deinit();
    var measured = std.testing.FailingAllocator.init(measured_arena.allocator(), .{});
    const mixed_private_source = "#\\u0061π\\u{62}";
    var mixed_private = Lexer.init(measured.allocator(), mixed_private_source);
    const mixed_private_name = try mixed_private.next();
    try std.testing.expectEqualStrings("#aπb", mixed_private_name.text);
    try std.testing.expectEqual(@as(usize, 1), measured.allocations);
    // `toOwnedSlice` shrinks the same list allocation to the exact token bytes;
    // no second allocation holds the decoded name without its `#` prefix.
    try std.testing.expectEqual(@as(usize, 1), measured.resize_index);

    var retry_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer retry_arena.deinit();
    var allocation_failure = std.testing.FailingAllocator.init(retry_arena.allocator(), .{ .fail_index = 0 });
    var failed_private = Lexer.init(allocation_failure.allocator(), mixed_private_source);
    try std.testing.expectError(error.OutOfMemory, failed_private.next());
    var retried_private = Lexer.init(retry_arena.allocator(), mixed_private_source);
    try std.testing.expectEqualStrings("#aπb", (try retried_private.next()).text);

    for ([_][]const u8{ "#\\u0030name", "#a\\u2603" }) |invalid_private_source| {
        var invalid_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer invalid_arena.deinit();
        var invalid_private = Lexer.init(invalid_arena.allocator(), invalid_private_source);
        try std.testing.expectError(LexError.UnexpectedCharacter, invalid_private.next());
    }
}

test "lexer ASCII identifier blocks preserve exact token boundaries" {
    const raw_cases = [_][]const u8{
        "abcdefgh+", // scalar tail ends immediately before one full block
        "abcdefghi+", // one complete continuation block
        "abcdefghij+", // one block plus a one-byte tail
        "abcdefghijklmnop+", // one block plus a seven-byte tail
        "abcdefghijklmnopq+", // two complete continuation blocks
        "abcdefghijklmnopqr+", // two blocks plus a one-byte tail
        "abcdefgh_01234567$rest+", // all ASCII IdentifierPart classes
        "abcdefghiπrest+", // Unicode continuation after a complete block
    };
    for (raw_cases) |source| {
        var no_memory: [0]u8 = .{};
        var failing = std.heap.FixedBufferAllocator.init(&no_memory);
        var lexer = Lexer.init(failing.allocator(), source);
        const identifier = try lexer.next();
        try std.testing.expectEqual(TokenKind.identifier, identifier.kind);
        try std.testing.expectEqualStrings(source[0 .. source.len - 1], identifier.text);
        try std.testing.expectEqual(@as(usize, 0), identifier.pos);
        try std.testing.expectEqual(source.len - 1, identifier.end);
        try std.testing.expect(!identifier.escaped_identifier);
        try std.testing.expectEqual(TokenKind.plus, (try lexer.next()).kind);
        try std.testing.expectEqual(TokenKind.eof, (try lexer.next()).kind);
    }

    const escaped_cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "\\u0061bcdefgh+", .expected = "abcdefgh" },
        .{ .source = "abcdefg\\u0068ij+", .expected = "abcdefghij" },
        .{ .source = "abcdefgh\\u0069j+", .expected = "abcdefghij" },
        .{ .source = "abcdefghi\\u006aklmnopqr+", .expected = "abcdefghijklmnopqr" },
    };
    for (escaped_cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), case.source);
        const identifier = try lexer.next();
        try std.testing.expectEqual(TokenKind.identifier, identifier.kind);
        try std.testing.expectEqualStrings(case.expected, identifier.text);
        try std.testing.expectEqual(@as(usize, 0), identifier.pos);
        try std.testing.expectEqual(case.source.len - 1, identifier.end);
        try std.testing.expect(identifier.escaped_identifier);
        try std.testing.expectEqual(TokenKind.plus, (try lexer.next()).kind);
        try std.testing.expectEqual(TokenKind.eof, (try lexer.next()).kind);
    }

    const private_cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "#abcdefghijklmnopq+", .expected = "#abcdefghijklmnopq" },
        .{ .source = "#abcdefghi\\u006aklmnopqr+", .expected = "#abcdefghijklmnopqr" },
    };
    for (private_cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), case.source);
        const private_name = try lexer.next();
        try std.testing.expectEqual(TokenKind.private_name, private_name.kind);
        try std.testing.expectEqualStrings(case.expected, private_name.text);
        try std.testing.expectEqual(@as(usize, 0), private_name.pos);
        try std.testing.expectEqual(case.source.len - 1, private_name.end);
        try std.testing.expectEqual(TokenKind.plus, (try lexer.next()).kind);
        try std.testing.expectEqual(TokenKind.eof, (try lexer.next()).kind);
    }

    const malformed_source = "abcdefghi\xff";
    var malformed = Lexer.init(std.testing.allocator, malformed_source);
    const prefix = try malformed.next();
    try std.testing.expectEqualStrings("abcdefghi", prefix.text);
    try std.testing.expectEqual(@as(usize, 9), prefix.end);
    try std.testing.expectError(LexError.UnexpectedCharacter, malformed.next());
}

test "lexer enforces Unicode 17 identifier start and continue properties" {
    const valid = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "π", .expected = "π" },
        .{ .source = "变量", .expected = "变量" },
        .{ .source = "\u{10400}", .expected = "\u{10400}" },
        .{ .source = "℘", .expected = "℘" }, // Other_ID_Start
        .{ .source = "a\u{0301}", .expected = "a\u{0301}" }, // combining ID_Continue
        .{ .source = "a\u{0660}", .expected = "a\u{0660}" }, // non-ASCII decimal digit
        .{ .source = "a‿", .expected = "a‿" }, // connector punctuation
        .{ .source = "a\u{200c}", .expected = "a\u{200c}" }, // ECMAScript addition
        .{ .source = "a\u{200d}", .expected = "a\u{200d}" },
        .{ .source = "\\u2118", .expected = "℘" },
        .{ .source = "a\\u0301", .expected = "a\u{0301}" },
        .{ .source = "a\\u200C", .expected = "a\u{200c}" },
        .{ .source = "\\u{10400}x", .expected = "\u{10400}x" },
    };
    for (valid) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), case.source);
        const token = try lexer.next();
        try std.testing.expectEqual(TokenKind.identifier, token.kind);
        try std.testing.expectEqualStrings(case.expected, token.text);
        try std.testing.expectEqual(@as(usize, 0), token.pos);
        try std.testing.expectEqual(case.source.len, token.end);
        try std.testing.expectEqual(TokenKind.eof, (try lexer.next()).kind);
    }

    const invalid_start = [_][]const u8{
        "\u{0301}", // continue-only combining mark
        "\u{0660}", // continue-only decimal digit
        "‿", // continue-only connector punctuation
        "\u{200c}",
        "\u{200d}",
        "☃", // symbol
        "¿", // punctuation
        "😀", // emoji
        "\u{0378}", // unassigned
        "\\u0301",
        "\\u0660",
        "\\u200C",
        "\\u200D",
        "\\u2603",
        "\\u{1F600}",
        "\\u{0378}",
        "\\uD800", // surrogate escape
        "\\u{110000}", // above the Unicode ceiling
        "\\u{}",
        "\\u00G0",
        "\xff", // malformed UTF-8
        "\xed\xa0\x80", // WTF-8 surrogate bytes
    };
    for (invalid_start) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        try std.testing.expectError(LexError.UnexpectedCharacter, lexer.next());
    }

    const invalid_continue = [_][]const u8{ "a☃", "a¿", "a😀", "a\u{0378}" };
    for (invalid_continue) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        const prefix = try lexer.next();
        try std.testing.expectEqualStrings("a", prefix.text);
        try std.testing.expectError(LexError.UnexpectedCharacter, lexer.next());
    }

    // NumericLiteral cannot be followed immediately by any IdentifierStart;
    // exercise every start representation consumed by `identStartLen`.
    for ([_][]const u8{ "3alpha", "3π", "3\\u0061" }) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        try std.testing.expectError(LexError.UnexpectedCharacter, lexer.next());
    }
}

test "lexer emits template quasis around ordinary substitution tokens" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var plain = Lexer.init(arena.allocator(), "`plain $ text \\${escaped}`");
    const plain_token = try plain.next();
    try std.testing.expectEqual(TokenKind.template_no_substitution, plain_token.kind);
    try std.testing.expectEqualStrings("plain $ text \\${escaped}", plain_token.text);

    var nested = Lexer.init(arena.allocator(), "`a${/}/.test('}') /* } */}b${`nested${1}`}c`");
    const expected = [_]struct { TokenKind, []const u8 }{
        .{ .template_head, "a" },
        .{ .regex, "}" },
        .{ .dot, "." },
        .{ .identifier, "test" },
        .{ .lparen, "(" },
        .{ .string, "}" },
        .{ .rparen, ")" },
        .{ .template_middle, "b" },
        .{ .template_head, "nested" },
        .{ .number, "1" },
        .{ .template_tail, "" },
        .{ .template_tail, "c" },
    };
    for (expected) |entry| {
        const token = try nested.next();
        try std.testing.expectEqual(entry.@"0", token.kind);
        try std.testing.expectEqualStrings(entry.@"1", token.text);
    }
    try std.testing.expectEqual(TokenKind.eof, (try nested.next()).kind);

    var unterminated = Lexer.init(arena.allocator(), "`head${1");
    try std.testing.expectEqual(TokenKind.template_head, (try unterminated.next()).kind);
    try std.testing.expectEqual(TokenKind.number, (try unterminated.next()).kind);
    try std.testing.expectError(LexError.UnterminatedString, unterminated.next());
}

test "lexer and RegExp share exact Unicode identifier classification" {
    for (0..0x110000) |value| {
        if (value >= 0xD800 and value <= 0xDFFF) continue;
        const cp: u21 = @intCast(value);
        try std.testing.expectEqual(regex.unicode.isIdentifierStart(cp), Lexer.isIdStartCp(cp));
        try std.testing.expectEqual(regex.unicode.isIdentifierContinue(cp), Lexer.isIdContinueCp(cp));
    }
}

test "lexer decodes string escapes" {
    const cases = [_]struct {
        source: []const u8,
        expected: []const u8,
        legacy: bool = false,
    }{
        .{ .source = "'\\n\\t\\r\\b\\f\\v'", .expected = "\n\t\r\x08\x0c\x0b" },
        .{ .source = "'\\0\\141\\377\\8\\9'", .expected = "\x00a\xc3\xbf89", .legacy = true },
        .{ .source = "'\\x41\\u0042\\u{43}\\uD83D\\uDE00\\uD800'", .expected = "ABC\xf0\x9f\x98\x80\xed\xa0\x80" },
        .{ .source = "'\\\\\\\'\\z'", .expected = "\\'z" },
    };
    for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), case.source);
        const token = try lexer.next();
        try std.testing.expectEqual(TokenKind.string, token.kind);
        try std.testing.expectEqualStrings(case.expected, token.text);
        try std.testing.expectEqual(case.legacy, token.legacy_octal);
    }
}

test "lexer borrows unescaped strings and allocates only for decoding" {
    const source = "'plain source-backed string'";
    var no_memory: [0]u8 = .{};
    var failing = std.heap.FixedBufferAllocator.init(&no_memory);
    var borrowed = Lexer.init(failing.allocator(), source);
    const token = try borrowed.next();
    try std.testing.expectEqualStrings("plain source-backed string", token.text);
    try std.testing.expectEqual(@intFromPtr(source.ptr + 1), @intFromPtr(token.text.ptr));
    try std.testing.expectEqual(TokenKind.eof, (try borrowed.next()).kind);

    var escaped = Lexer.init(failing.allocator(), "'plain\\nstring'");
    try std.testing.expectError(error.OutOfMemory, escaped.next());

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var measured = std.testing.FailingAllocator.init(arena.allocator(), .{});
    var decoded = Lexer.init(measured.allocator(), "'raw\\nspan\\u0021tail'");
    const decoded_token = try decoded.next();
    try std.testing.expectEqualStrings("raw\nspan!tail", decoded_token.text);
    try std.testing.expectEqual(@as(usize, 1), measured.allocations);
    try std.testing.expectEqual(@as(usize, 0), measured.resize_index);
    try std.testing.expectEqual(decoded_token.text.len, measured.allocated_bytes);

    var failure_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer failure_arena.deinit();
    var allocation_failure = std.testing.FailingAllocator.init(failure_arena.allocator(), .{ .fail_index = 0 });
    var retryable = Lexer.init(allocation_failure.allocator(), "'raw\\nspan\\u0021tail'");
    try std.testing.expectError(error.OutOfMemory, retryable.next());
    try std.testing.expectEqual(@as(usize, 0), retryable.i);
    retryable.arena = failure_arena.allocator();
    try std.testing.expectEqualStrings("raw\nspan!tail", (try retryable.next()).text);
}

test "lexer reports malformed string escapes at their original offsets" {
    const strings = [_][]const u8{
        "'\\x0'",
        "'\\xGG'",
        "'\\u123'",
        "'\\u{}'",
        "'\\u{110000}'",
        "'\\u{1_0}'",
    };
    for (strings) |source| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lexer = Lexer.init(arena.allocator(), source);
        try std.testing.expectError(LexError.UnexpectedCharacter, lexer.next());
        try std.testing.expectEqual(std.mem.indexOfScalar(u8, source, '\\').?, lexer.errorOffset());
    }
}

test "lexer rejects raw line terminators in literals" {
    const strings = [_][]const u8{
        "'\n'",
        "'\r'",
    };
    for (strings) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), src);
        try std.testing.expectError(LexError.UnterminatedString, lx.next());
    }

    const regexes = [_][]const u8{
        "/\n/",
        "/\r/",
        "/\xe2\x80\xa8/",
        "/\xe2\x80\xa9/",
        "/\\\n/",
        "/\\\xe2\x80\xa8/",
    };
    for (regexes) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), src);
        try std.testing.expectError(LexError.UnterminatedString, lx.next());
    }
}

test "lexer permits json-superset string separators" {
    const strings = [_]struct { src: []const u8, expected: []const u8 }{
        .{ .src = "'\xe2\x80\xa8'", .expected = "\xe2\x80\xa8" },
        .{ .src = "'\xe2\x80\xa9'", .expected = "\xe2\x80\xa9" },
    };
    for (strings) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), case.src);
        const t = try lx.next();
        try std.testing.expectEqual(TokenKind.string, t.kind);
        try std.testing.expectEqualStrings(case.expected, t.text);
    }
}

test "lexer string line continuations accept all line terminators" {
    const strings = [_][]const u8{
        "'a\\\nb'",
        "'a\\\r\nb'",
        "'a\\\xe2\x80\xa8b'",
        "'a\\\xe2\x80\xa9b'",
    };
    for (strings) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), src);
        const t = try lx.next();
        try std.testing.expectEqual(TokenKind.string, t.kind);
        try std.testing.expectEqualStrings("ab", t.text);
    }
}

test "lexer handles multi-char operators and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init(arena.allocator(), "a === b // trailing\n!== c");
    try std.testing.expectEqual(TokenKind.identifier, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.eq_strict, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.identifier, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.neq_strict, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.identifier, (try lx.next()).kind);
}

test "lexer records the first accepted Annex B HTML-like comment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = "var before = 1;\n  --> hidden\n<!-- second\nvar after = 2;";
    var lexer = Lexer.init(arena.allocator(), source);
    while ((try lexer.next()).kind != .eof) {}
    try std.testing.expectEqual(std.mem.indexOf(u8, source, "-->").?, lexer.htmlCommentOffset().?);

    var ordinary = Lexer.init(arena.allocator(), "var before = 1; // ordinary\nvar after = 2;");
    while ((try ordinary.next()).kind != .eof) {}
    try std.testing.expectEqual(@as(?usize, null), ordinary.htmlCommentOffset());
}

test "lexer hashbang comments stop at all line terminators" {
    const cases = [_][]const u8{
        "#! hashbang\n{}",
        "#! hashbang\r{}",
        "#! hashbang\xe2\x80\xa8{}",
        "#! hashbang\xe2\x80\xa9{}",
    };
    for (cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), src);
        try std.testing.expectEqual(TokenKind.lbrace, (try lx.next()).kind);
        try std.testing.expectEqual(TokenKind.rbrace, (try lx.next()).kind);
        try std.testing.expectEqual(TokenKind.eof, (try lx.next()).kind);
    }
}

test "lexer single-line comments allow WTF-8 surrogate bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lx = Lexer.init(arena.allocator(), "// comment \xed\xa0\x80 text\n{}");
    try std.testing.expectEqual(TokenKind.lbrace, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.rbrace, (try lx.next()).kind);
    try std.testing.expectEqual(TokenKind.eof, (try lx.next()).kind);
}

test "lexer Clinger float and hex fast paths match exact IEEE-754 and diagnostics" {
    const decimal_cases = [_][]const u8{
        "0",                       "0.0",                    ".0",
        "0.",                      "1.",                     "1.e0",
        "0.e5",                    "0.000000e9999",          "0.000000e-9999",
        "0.5",                     ".5",                     ".25",
        ".125e-2",                 "3.14159265358979",       "0.00000123456789",
        "0.0000000000000000000001", "0.00000000000000000000001",
        "1e22",                    "9e22",                   "9e36",
        "9e37",                    "1.23456789012345e22",    "1.23456789012345e-22",
        "1.23456789012345e+10",    "999999999999999",        "9999999999999999",
        "999999999999999.0",       "123456789012345.",       "12345678901234.5e23",
        "0.005e25",                "0.005e30",               "1e-05",
        "1.5E+03",                 "5e-324",                 "1.7976931348623157e308",
        "1_000.5",                 "1.2_3e+4_5",
    };
    for (decimal_cases) |src| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), src);
        const t = try lx.next();
        try std.testing.expectEqual(TokenKind.number, t.kind);
        try std.testing.expect(!t.legacy_octal);
        try std.testing.expectEqualStrings(src, t.text);
        try std.testing.expectEqual(TokenKind.eof, (try lx.next()).kind);

        // Compare bit-for-bit against std.fmt.parseFloat on separator-stripped text.
        var cleaned: std.ArrayList(u8) = .empty;
        for (src) |ch| if (ch != '_') try cleaned.append(arena.allocator(), ch);
        const expected = try std.fmt.parseFloat(f64, cleaned.items);
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(t.numberValue())));
    }

    const hex_cases = [_]struct { src: []const u8, expected: f64 }{
        .{ .src = "0x0", .expected = 0.0 },
        .{ .src = "0x000000000000000000ff", .expected = 255.0 },
        .{ .src = "0xdeadbeef", .expected = @floatFromInt(@as(u64, 0xdeadbeef)) },
        .{ .src = "0X1F_FF", .expected = 0x1fff },
        .{ .src = "0x1fffffffffffff", .expected = @floatFromInt(@as(u64, 0x1fffffffffffff)) },
        .{ .src = "0xffffffffffffffff", .expected = @floatFromInt(@as(u64, 0xffffffffffffffff)) },
        .{ .src = "0x10000000000000000", .expected = @floatFromInt(@as(u128, 0x10000000000000000)) },
    };
    for (hex_cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), case.src);
        const t = try lx.next();
        try std.testing.expectEqual(TokenKind.number, t.kind);
        try std.testing.expectEqual(@as(u64, @bitCast(case.expected)), @as(u64, @bitCast(t.numberValue())));
        try std.testing.expectEqual(TokenKind.eof, (try lx.next()).kind);
    }

    // Legacy octal / non-octal-decimal flags must remain preserved.
    // Per ECMA-262 12.9.3 + B.1.1, a NonOctalDecimalIntegerLiteral (`08.5`)
    // accepts a fractional part, whereas a LegacyOctalIntegerLiteral (`01.5`)
    // terminates before `.` (yielding `01` followed by `.5`).
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), "010 08 08.5 01.5");
        const t1 = try lx.next();
        try std.testing.expect(t1.legacy_octal);
        try std.testing.expectEqual(@as(f64, 8.0), t1.numberValue());
        const t2 = try lx.next();
        try std.testing.expect(t2.legacy_octal);
        try std.testing.expectEqual(@as(f64, 8.0), t2.numberValue());
        const t3 = try lx.next();
        try std.testing.expect(t3.legacy_octal);
        try std.testing.expectEqual(@as(f64, 8.5), t3.numberValue());
        const t4 = try lx.next();
        try std.testing.expect(t4.legacy_octal);
        try std.testing.expectEqual(@as(f64, 1.0), t4.numberValue());
        const t5 = try lx.next();
        try std.testing.expect(!t5.legacy_octal);
        try std.testing.expectEqual(@as(f64, 0.5), t5.numberValue());
    }

    // BigInt literals must still route to BigInt tokens.
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), "0n 0xffn");
        const b1 = try lx.next();
        try std.testing.expect(b1.is_bigint);
        try std.testing.expectEqual(@as(i128, 0), b1.bigintValue());
        const b2 = try lx.next();
        try std.testing.expect(b2.is_bigint);
        try std.testing.expectEqual(@as(i128, 255), b2.bigintValue());
    }

    // Trailing dot / property access (`1..toString()`, `1.2.toString()`).
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), "1..toString");
        const n = try lx.next();
        try std.testing.expectEqual(@as(f64, 1.0), n.numberValue());
        try std.testing.expectEqual(TokenKind.dot, (try lx.next()).kind);
        try std.testing.expectEqualStrings("toString", (try lx.next()).text);
    }

    // Malformed numbers must keep exact error kinds and diagnostic reasons.
    const bad_cases = [_]struct { src: []const u8, err: LexError, reason: DiagnosticReason }{
        .{ .src = "1e", .err = LexError.InvalidNumber, .reason = .missing_exponent_digits },
        .{ .src = "1.5e+", .err = LexError.InvalidNumber, .reason = .missing_exponent_digits },
        .{ .src = "1.5e-", .err = LexError.InvalidNumber, .reason = .missing_exponent_digits },
        .{ .src = "1.5e_2", .err = LexError.InvalidNumber, .reason = .missing_exponent_digits },
        .{ .src = "0x", .err = LexError.InvalidNumber, .reason = .missing_hex_digits },
        .{ .src = "0x_1", .err = LexError.InvalidNumber, .reason = .missing_hex_digits },
        .{ .src = "1.5n", .err = LexError.InvalidNumber, .reason = .numeric_identifier },
        .{ .src = "1e2n", .err = LexError.InvalidNumber, .reason = .numeric_identifier },
        .{ .src = "0._5", .err = LexError.InvalidNumber, .reason = .numeric_identifier },
        .{ .src = "1.5foo", .err = LexError.UnexpectedCharacter, .reason = .numeric_identifier },
        .{ .src = "0x1g", .err = LexError.UnexpectedCharacter, .reason = .numeric_identifier },
    };
    for (bad_cases) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var lx = Lexer.init(arena.allocator(), case.src);
        try std.testing.expectError(case.err, lx.next());
        try std.testing.expectEqual(case.reason, lx.last_error_reason);
    }
}

test "lexer caches exact line_terminator_before across all line terminators, comments, and regex reinterpretation (#1211)" {
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(Token));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "a b\nc\rd\r\ne/*same*/f/*\n*/g//cmt\nh\u{2028}i\u{2029}j\n/re/g";
    var lx = Lexer.init(arena.allocator(), src);
    const expected = [_]struct { text: []const u8, lt: bool }{
        .{ .text = "a", .lt = false },
        .{ .text = "b", .lt = false },
        .{ .text = "c", .lt = true },
        .{ .text = "d", .lt = true },
        .{ .text = "e", .lt = true },
        .{ .text = "f", .lt = false },
        .{ .text = "g", .lt = true },
        .{ .text = "h", .lt = true },
        .{ .text = "i", .lt = true },
        .{ .text = "j", .lt = true },
    };
    for (expected) |exp| {
        const tok_item = try lx.nextWithGoal(.div);
        try std.testing.expectEqualStrings(exp.text, tok_item.text);
        try std.testing.expectEqual(exp.lt, tok_item.line_terminator_before);
    }
    const slash = try lx.nextWithGoal(.div);
    try std.testing.expectEqual(TokenKind.slash, slash.kind);
    try std.testing.expect(slash.line_terminator_before);
    const re = try lx.reinterpretSlashAsRegex(slash);
    try std.testing.expectEqual(TokenKind.regex, re.kind);
    try std.testing.expect(re.line_terminator_before);
}
