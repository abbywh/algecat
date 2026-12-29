# Algecat Roadmap: Multi-Op Fusion, Tuple/Row Types, and Windowing

Algecat provides swappable row-oriented and Arrow-columnar monoid accumulators behind the same algebra, so callers can ingest rows, slices, or zero-copy Arrow batches interchangeably and merge their states freely.

It now has:
- A zero-dependency Arrow C Data Interface ABI (`src/arrow.zig`, `ARROW_FLAG_NULLABLE`, `comptime nullable: bool`).
- A comptime-verified monoid combinator contract (`src/types.zig` `assertCombinator`).
- `BaseOp` / `Op` specs with `KernelKind` tagging, `dedupeBaseOps`, and single-column `Fused` composition (`src/op.zig`, `src/combinators/fused.zig`).
- Shared stateless Arrow/SIMD kernels (`src/kernels/laned.zig`, `src/kernels/count.zig`) powering `Sum`, `Min`, `Max`, `Count`, `Fused`, and `fused.Average`.
- `ValidityBitmap.chunks` / `countValid` and a property + edge-case + fuzz oracle harness (`src/laws.zig`) covering every legal `(Op, T)` pair.

The next milestones build directly on this foundation without breaking zero-copy Arrow ingestion or the monoid laws.

```mermaid
graph TD
    A[Same-Column Fusion & Kernels] --> B[1. Tuple / Row & Multi-Column Fusion]
    B --> C[2. Windowing]
    B --> D[Law & Fuzz Harness]
    C --> D
```

---

## 1. Multi-Column Batch Fusion (Remaining)

**Goal:** Extend single-column `Fused` to compute multiple aggregates across different columns in a single batch call, skipping unreferenced columns entirely.

### Design
- Define a comptime **aggregate spec** (e.g. `AggSpec = struct { op: Op, col: usize }`).
- Group `specs` by column index at comptime and reuse single-column `Fused` per referenced column.
- Expose `updateFromArrowBatch(comptime nullables: []const bool, arrays: []const *const ArrowArray)`.
- Skip unreferenced columns entirely.

### Testing
- Oracle check: compare fused batch output against running each `Op` independently on its column.
- Monoid laws: verify associativity, identity, and split-homomorphism across random multi-column spec subsets.

---

## 2. Tuple / Row Types (Multi-Column & Keyed Aggregates)

**Goal:** Operate over multi-column rows and Arrow struct/batch inputs, enabling both row-wise combinators and grouped (`GROUP BY`) aggregation.

### Design
- **Arrow Struct layout (`n_children > 0`):**
  - An Arrow struct column stores its own optional validity bitmap (`buffers[0]`) plus child arrays in `children[0..n_children]`.
  - Effective row validity is the bitwise AND of the parent struct bitmap and each child's bitmap (when nullable).
- **Row / RecordBatch abstraction:**
  - Introduce a lightweight zero-copy `RecordBatch` view (`columns: []const *const ArrowArray`, `schemas: []const *const ArrowSchema`, `length: i64`).
  - Support `comptime` Zig struct/tuple input types `T` in addition to scalar `types.legal_input_types`.
- **Two use cases to keep distinct:**
  1. **Product monoid (tuple of independent aggregates):** combine `(OpA(T0), OpB(T1))` element-wise — naturally falls out of Multi-Op Fusion above.
  2. **Keyed / grouped aggregation (`Map<Key, Acc>`):** hash or sort-based grouping mapping a key column/tuple to a fused accumulator state.
     - Keep memory allocation explicit (caller-provided `Allocator`), keeping core kernels allocation-free.
     - Support merging two partial group maps via `acc.merge(&other_acc)` for parallel execution.
- **Nullability:**
  - Pass per-column `comptime nullable` flags so non-nullable key/value columns keep their branchless fast paths.

### Testing
- Extend `src/laws.zig` with a small `RecordBatch` generator (aligned/unaligned offsets, per-column null patterns, struct-level null masks).
- Verify grouped aggregation against a simple reference hash-map oracle calling `update` row by row.
- Check both `null_key` group handling (Arrow SQL semantics: nulls group together) and empty batches.

---

## 3. Windowing (Sliding / Tumbling / Session Windows)

**Goal:** Support bounded-memory streaming and batch window aggregations using the existing monoid algebra.

> **Scope:** Exact windows are out of scope for now. Start with tile-based aggregation — see [TILING.md](TILING.md).

### Design
- Leverage **invertibility vs. non-invertibility** explicitly:
  - **Group-like (invertible) ops** (`Count`, `Sum`, `Average`): support O(1) slide via add/subtract when no overflow/precision loss occurs.
  - **Monoid-only ops** (`Min`, `Max`, `Variance`): do **not** require subtraction. Use a **two-stack monoid queue** (amortized O(1) per slide) or **pane aggregation**.
- **The 3 window models (following Chronon):**
  1. **Row-frame windows:** store active events and maintain the window aggregate with a **two-stack monoid queue** (push right, pop left, rebalance with `merge` once — amortized O(1) per slide, works for arbitrary monoids).
  2. **Sawtooth windows (time-bucketed):** maintain a **banker's queue over time buckets** so sliding windows merge bucket-level partial aggregates without retaining every raw event. Start with the clean scalar/monoid bucket queue, then iterate on a flat ring-buffer / SIMD-friendly layout to vectorize bucket folds and merges.
  3. **Hopping windows** (fixed size `W`, slide `S`): compute pane size `gcd(W, S)`, aggregate each pane once with `updateFromArrow` (running full SIMD kernels *inside* each pane), and merge active panes per window output.
- **Memory model:**
  - Keep pane and bucket ring buffers caller-allocated (fixed capacity for bounded memory, TigerStyle-friendly).

### Testing
- Oracle check: for every window `[start, end)`, compare windowed output against a fresh `C.init()` folded directly over `rows[start..end]`.
- Edge cases: `W == S`, `W = 1`, `len < W`, empty batches, empty/all-null buckets and panes, poisoned out-of-window slots, and cross-batch windows (bucket/pane spanning two `ArrowArray`s).

---

## 4. Expand Aggregate Library

Once fusion, row/tuple types, and windowing are in place, fill in more monoid aggregates using the exact same `assertCombinator` contract and `src/laws.zig` harness:
- **Statistical:** SIMD `Variance` (chunked Chan parallel merge over panes), `StdDev`, `Covariance`, `Correlation`.
- **Order & selection:** `First`, `Last`, `ArgMin`, `ArgMax` (row/tuple-backed).
- **Sketch / approximate:** `HyperLogLog` (cardinality), `TDigest` / `DDSketch` (quantiles), `CountMinSketch` (frequency).
- **String / bool:** `BoolAnd`, `BoolOr`, `MinLen` / `MaxLen` on UTF-8 offset buffers.

---

## 5. Rust / C++ API Design (C ABI Boundary)

Because algecat is zero-dependency and targets Arrow's C Data Interface, both Rust and C++ bindings sit cleanly on top of a small, stable `extern "C"` ABI exported by the Zig library:

- **Opaque handles & explicit lifecycle:**
  - Expose opaque accumulator/plan handles (`create`, `update_arrow`, `merge`, `finalize`, `destroy`) with caller-controlled allocation or explicit error codes (no exceptions or panics across the FFI boundary).
  - Accept `*const ArrowSchema` and `*const ArrowArray` directly so Rust (`arrow-rs`) and C++ (`arrow-cpp` / DuckDB / Velox) pass zero-copy buffers without copying.
- **Generated C header:**
  - Ship a minimal `include/algecat.h` (pure C99, matching `ArrowSchema` / `ArrowArray` structs) usable directly from C++ (with a thin RAII wrapper class) and from Rust (`extern "C"` bindings or `bindgen`).
- **Ergonomic thin wrappers:**
  - **C++:** RAII handle wrappers, `std::span` / Arrow C Data Interface adapters, and typed `finalize()` results.
  - **Rust (DataFusion-ready):**
    - Real typed handles implementing `Drop` (and `Send`/`Sync` where valid) wrapping the opaque C ABI handles — no raw pointers exposed to callers.
    - Direct `arrow-array` FFI conversion via `to_raw` into `*const ArrowSchema` / `*const ArrowArray` for zero-copy batch ingestion.
    - Direct adapters for DataFusion's `Accumulator` trait (`update_batch`, `merge_batch`, `evaluate`, and `state()` serialization/deserialization for distributed shuffles) without requiring a UDF wrapper.
    - Future `GroupsAccumulator` adapter once grouped aggregation lands, passing `group_indices` + Arrow batches straight to algecat without per-group dynamic dispatch.

    Sketch — feeding simple rows/values directly:
    ```rust
    let mut sum = algecat::Sum::<i64>::new();
    sum.update(10);
    sum.update_slice(&[20, 30, 40]);

    let mut other = algecat::Sum::<i64>::new();
    other.update(5);
    sum.merge(&other);
    assert_eq!(sum.finalize(), 105);
    ```

    Sketch — implementing DataFusion's `Accumulator` directly:
    ```rust
    impl Accumulator for AlgecatSum<i64> {
        fn update_batch(&mut self, values: &[ArrayRef]) -> Result<()> {
            let (array, schema) = arrow_array::ffi::to_ffi(&values[0].to_data())?;
            self.inner.update_arrow(&schema, &array)?;
            Ok(())
        }

        fn state(&mut self) -> Result<Vec<ScalarValue>> {
            Ok(vec![ScalarValue::from(self.inner.finalize())])
        }

        fn merge_batch(&mut self, states: &[ArrayRef]) -> Result<()> {
            let (array, schema) = arrow_array::ffi::to_ffi(&states[0].to_data())?;
            self.inner.update_arrow(&schema, &array)?;
            Ok(())
        }

        fn evaluate(&mut self) -> Result<ScalarValue> {
            Ok(ScalarValue::from(self.inner.finalize()))
        }
    }
    ```
- **Versioning & safety:**
  - Version the C ABI structs/symbols, keep all functions returning explicit status codes, and validate ABI layout/sizes with comptime assertions.
- **DataFusion & DataFusion Comet plugins:**
  - **DataFusion plugin:** Execute algecat node/edge specs (`col`, `agg`, `tile`, `window`) directly as a custom physical operator (plus `Accumulator`/`GroupsAccumulator` for plain aggs), streaming Arrow batches zero-copy in and out (`to_ffi` / `from_ffi` via `algecat_drain_arrow`). Algecat specs are first-class — this is **not** a SQL-rewriting optimizer plugin.
  - **DataFusion Comet plugin:** Spark native execution plugin running the same algecat spec graph and C ABI kernels directly, so Spark, DataFusion, and standalone callers all share one execution core.

---

## 6. User-Facing Documentation

- **Zig API docs:** Run `zig build docs` (or `std.Build` `getEmittedDocs()`) generated directly from `///` doc comments on `Op`, `arrow`, and combinators.
- **C ABI reference:** Keep `include/algecat.h` self-documented with lifecycle, ownership, thread-safety, and nullability contracts.
- **Guides & examples:** Short runnable examples covering:
  - Row / slice ingestion (`update`, `bulkMerge`, `merge`, `finalize`).
  - Zero-copy Arrow ingestion (`ArrowSchema` + `ArrowArray`, `ARROW_FLAG_NULLABLE`).
  - Fused multi-op batches, windowing (`row-frame`, `sawtooth`, `hopping`), and grouped aggregation.
  - Rust (`Accumulator`) and C++ RAII integration snippets.
- **Aggregate catalog:** Table of supported `(Op, InputType)` pairs, output types, null semantics, invertibility, and SIMD/fast-path status.

---

## Recommended Implementation Order

1. **Multi-column `RecordBatch` view + Product-Monoid fusion** — unlocks multi-column pipelines.
2. **Hopping pane-based windows** — reuses `merge` and existing SIMD kernels with fixed ring buffers.
3. **Row-frame windows (two-stack monoid queue)** — stores active events, handles `Min`, `Max`, `Variance` in amortized O(1).
4. **Sawtooth windows (banker's queue over time buckets)** — start with the monoid bucket queue, then iterate to vectorize bucket folds and merges.
5. **Keyed / Grouped aggregation (`GROUP BY`)** — builds on `RecordBatch` and `Fused` with caller-provided allocator.
6. **More aggregates** — chunked `Variance`/`StdDev`, `ArgMin`/`ArgMax`, `HyperLogLog`, `TDigest`, bool/string ops.
7. **Rust / C++ API (C ABI boundary)** — stable `extern "C"` exports, `include/algecat.h`, and thin RAII / safe Rust wrappers.
8. **DataFusion & DataFusion Comet plugins** — execute algecat node/edge specs directly as custom physical operators over zero-copy Arrow C Data Interface (no SQL rewriting).
9. **User-facing docs** — generated Zig docs, C ABI header docs, runnable examples, and aggregate catalog.
