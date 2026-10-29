// A name not written as one - a digit, a keyword, words with a space - is
// written as Zig writes it, `@"..."`: a host's enum named by digits among
// them, as a keyboard's are, is reached this way.
enum Key { @"0", @"1", a }

const k: Key = .@"1";
print(k == Key.@"1", int(Key.@"1"), k.name());
// out: true 1 1

struct Odd {
    var @"while": int = 3;
}
const o = Odd{ .@"while" = 4 };
print(o.@"while", Odd{}.@"while");
// out: 4 3

const @"two words" = 2;
print(@"two words" + 1);
// out: 3

fn which(key: Key) string {
    return switch (key) {
        .@"0" => "nought",
        .@"1" => "one",
        .a => "a",
    };
}
print(which(.@"0"), which(Key.a));
// out: nought a
