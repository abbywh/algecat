pub const Op = enum {
    sum,
    average,
    count,

    pub fn Combinator(comptime self: Op, comptime T: type) {
    const C = switch (self) {
        .sum => simple.Sum(T),
        .average => simple.Average(T),
        .count => simple.Count(T)
    }
    types.assertCombinator(C);
    return c;
    }
}
