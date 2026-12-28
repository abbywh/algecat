Like Algebird, but written in Zig and handles SIMD a bit better.

See [POLICIES.md](POLICIES.md) for AI and general usage policies.

## Differences from Algebird

- **Aggregation strategies as a first-class layer:** Unlike Algebird, which leaves grouping,
  windowing, and scheduling to the surrounding engine (Scalding, Summingbird), Algecat
  also includes aggregation strategies. This is because it would be hard to vectorize kernels without fusing the strategy into the aggregate itself.
- **Zero-dependency:** Similar to DuckDB, we do not declare dependencies on Arrow and instead rely on the ABI contract, making algecat zero dependency.
