const std = @import("std");
const expect = std.testing.expect;

pub const Token = enum {
    number,
    plus,
    minus,
    slash,
    asterisk,

    pub const symbols: []const Token = &.{ .plus, .minus, .slash, .asterisk };
};

pub fn tokenIsSymbol(token: Token) bool {
    return switch (token) {
        ..[Token.symbols] => true,
        // Equivalent to:
        // .plus, .minus, .slash, .asterisk => true,
        .number => false,
    };
}

test "is token a symbol" {
    try expect(!tokenIsSymbol(.number));
    try expect(tokenIsSymbol(.plus));
}

// test
