Like Algebird, but written in Zig and handles SIMD a bit better.

See [POLICIES.md](POLICIES.md) for AI and general usage policies.

## Why Zig

I like Zig. But since this is a bit of a unique choice in the data processing ecosystem, here are my justifications:

1. Scala is very good but abstraction is not free

Scala is still sort of the best language for these projects. However, the 2 main routes for building these types of projects both have draw backs:

### Higher Kind Types + Combinators

This is the cleanest code, but generally views of arrays and such have significant cost. You can write fast ones but tend to run into the second problem:

### Case Classes and JVM headers

Case classes are really good and you can squeeze amazing performance out of them. However, I feel that I have hit an upper ceiling at times working on data processing engines, where I profile the heap and it's ~40% object headers.

Project Valhalla is going to fix this quite well but is still experimental.

### Vector API

Java Vector API is as fast and potentially more mature than Zig Vector. But I don't love building on it heavily since it is incubating.

### Do not try this at home

I am a big JVM believer and think you should use it whenever possible. This rewrite is for a tiny last % of performance that will probably just be solved in the next 2-3 years.

2. Rust macros are really hard for this project

I do not like metaprogramming in Rust. I find using higher kind types to work will in things like DataFusion, but row by row datafusion has pretty significant drawbacks compared to a kernal that is generating them first class.

This project will eventually have a Rust API to integrate into datafusion.

3. I like simple langauges with good build tools

I tend to write code in the simplest language that will get the job done. To me, a language is best when there's one way to write something. Somehow I still end up writing Scala most of the time.

I also hate debugging builds so I only choose langauges that have good build tools.

## Differences from Algebird

- **Aggregation strategies as a first-class layer:** Unlike Algebird, which leaves grouping,
  windowing, and scheduling to the surrounding engine (Scalding, Summingbird), Algecat
  also includes performant, opinionated reducers. This is mostly to allow transduction of the upstream operations chains into one SIMD based kernel.
- **Zero-dependency:** Similar to DuckDB, we do not declare dependencies on Arrow and instead rely on the ABI contract, making algecat zero dependency.
