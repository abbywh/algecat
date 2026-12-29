# Tiling Plan

Algecat pipelines are built as a small DAG of **nodes and edges**: callers describe columns,
aggregates, time tiles, and (later) windows as pure data, then compile and push Arrow batches.

```mermaid
graph LR
    TS[col: ts] --> T[tile: 1h]
    VAL[col: val] --> A[agg: sum, count, min]
    A --> T
    T -- on_run_change --> W1[window: 24h]
    T -- on_close --> S[archive sink]
```

## Node Kinds

1. **`col`** — a typed input column (`ts: i64`, `val: f64`).
2. **`agg`** *(built)* — `Op`s over a column node; lowers to `Fused(T, ops)` and the stateless
   kernels in `src/kernels/laned.zig` and `src/kernels/count.zig`.
3. **`tile`** *(next)* — defines time buckets (`bucket_len`, optional `allowed_lateness`) over an
   `agg` node and a timestamp column node. Knows nothing about window width or emission timing.
4. **`window` / reduce** *(deferred)* — consumes a `tile` node and applies `max_width` (e.g. last
   24 hourly tiles, last 7 daily tiles).

## Edges & `EmitPolicy`

Edges reference upstream nodes and carry an `EmitPolicy` controlling *when* tiles flow downstream,
so the same `tile` node can feed both low-latency and closed-once consumers:

```zig
pub const EmitPolicy = enum {
    on_run_change, // partial tiles when bucket_start changes (works with or without watermark)
    on_close,      // finalized tiles once watermark closes bucket (requires allowed_lateness)
    on_flush,      // emit only at end-of-stream flush
};
```

Fan-out is free: one `hourly` tile node can feed `last_24h` (`on_run_change`) and an archive sink
(`on_close`) without re-reading raw rows, and multiple `agg` nodes referencing the same column
deduplicate shared `BaseOp`s during lowering.

---

## Zig UX (comptime graph)

In Zig, the graph is `comptime` and lowers directly to `Fused(T, ops)` with zero runtime dispatch.
`bucket_len` and `allowed_lateness` stay **runtime** values to avoid comptime instantiation
explosion (changing tile duration or lateness does not compile a new type).

```zig
pub const TileSpec = struct {
    bucket_len: i64,               // > 0, unit-agnostic ticks
    allowed_lateness: ?i64 = null, // null = emit-on-run-change; non-null = watermark
};

const ts  = algecat.col(i64, 0);
const val = algecat.col(f64, 1);

const stats  = algecat.agg(val, &.{ .sum, .count, .min });
const hourly = algecat.tile(stats, ts, .{
    .bucket_len = hour,
    .allowed_lateness = 5 * minute, // or null for emit-on-run-change
});
// later:
const last_24h = algecat.window(hourly, .{ .max_width = 24 });
const last_7d  = algecat.window(hourly, .{ .max_width = 168 });
```

### Internal Mechanics (owned by algecat)

- **Bucket key:** `bucket_start_ns = @divFloor(ts, bucket_len_ns) * bucket_len_ns`.
- **Cross-batch state:** tracks `current_bucket_start_ns: ?i64` (or open buckets when
  `allowed_lateness != null`). Continuing the same bucket folds into the existing tile state;
  downstream emission timing is governed by the edge's `EmitPolicy`.
- **Zero-copy Arrow slicing:** `ArrowArray.slice(start, len)` adjusts `offset` and `length`, sets
  **`null_count = if (parent.null_count == 0) 0 else -1`** (parent's positive count is invalid for
  a sub-slice), and sets **`release = null`** (parent keeps ownership).
- **Empty batches** (`length == 0`) are no-ops.

```zig
pub fn Tile(comptime C: type) type {
    return struct {
        bucket_start_ns: i64,
        state: C,
    };
}
```

---

## C / Rust UX (runtime graph)

At the C ABI boundary, `algecat_graph_t` is a small runtime DAG of integer `node_id`s that
compiles down to the pre-specialized Zig kernels. Per-batch dispatch overhead is negligible once
work runs inside the vectorized `laned` / `count` kernels.

```c
algecat_graph_t *g = algecat_graph_create();

algecat_node_t ts    = algecat_col(g, 0, ALGECAT_I64);
algecat_node_t val   = algecat_col(g, 1, ALGECAT_F64);
algecat_node_t stats = algecat_agg(g, val, (algecat_op_t[]){
    ALGECAT_OP_SUM, ALGECAT_OP_COUNT, ALGECAT_OP_MIN,
}, 3);
typedef enum {
    ALGECAT_EMIT_ON_RUN_CHANGE = 0,
    ALGECAT_EMIT_ON_CLOSE = 1,
    ALGECAT_EMIT_ON_FLUSH = 2,
} algecat_emit_policy_t;

algecat_node_t hourly = algecat_tile(
    g, stats, ts,
    3600LL * 1000 * 1000 * 1000, /* bucket_len */
    300LL * 1000 * 1000 * 1000   /* allowed_lateness (or < 0 / optional flag for none) */
);
/* later:
algecat_node_t last_24h = algecat_window(g, hourly, ALGECAT_EMIT_ON_RUN_CHANGE, 24);
algecat_node_t last_7d  = algecat_window(g, hourly, ALGECAT_EMIT_ON_CLOSE, 168);
*/

algecat_plan_t *plan = NULL;
algecat_compile_output_t out = {
    .node = hourly,
    .emit = ALGECAT_EMIT_ON_CLOSE,
};
algecat_compile(g, &out, 1, &plan);

for (size_t i = 0; i < batch_count; i++) {
    algecat_push_arrow(plan, schemas, batches[i], 2);
}

algecat_flush(plan);
algecat_plan_destroy(plan);
algecat_graph_destroy(g);
```

- Pure declarative DAG — easy to inspect, validate (cycles, type mismatches), and lower before
  touching a single row.
- No hardcoded single-tiler API shape; new node kinds (`window`, multi-column `agg`) are one extra
  constructor.
- No giant query optimizer: each node is a small tagged struct with input `node_id`s.
- Rust wrappers can expose typed node handles over `algecat_graph_t` / `algecat_plan_t` with
  `Drop` and pass Arrow arrays directly via `to_ffi` / `to_raw`.

---

## Timestamp Semantics (Settled for Stage 1)

- **Emit-on-run-change (O(1) active bucket):** whenever `bucket_start` changes, emit the current
  tile and reset. Out-of-order rows simply emit another partial tile for that `bucket_start`,
  merged downstream by `bucket_start` — valid because all ops are commutative monoids (and future
  `First`/`Last`/`FirstK`/`LastK` stay commutative by keying on `event_ts` via `ArgMin`/`ArgMax`
  or bounded heaps, Chronon-style).
- **Optional watermark (`allowed_lateness`, P0 runtime field):** included in `TileSpec` as `?i64`
  so callers can configure different lateness bounds per context without multiplying comptime types.
  - `allowed_lateness == null`: single active bucket, zero allocation, emit partial tiles on run
    change.
  - `allowed_lateness != null`: caller passes an explicit `Allocator` for open buckets and closes
    each bucket once `max_seen_ts - allowed_lateness >= bucket_end` (still open: drop rows arriving
    after a bucket closed vs. emit them as late partials).
- **Null timestamps:** drop the row (`comptime ts_nullable: bool` compiles the check out when
  non-nullable).
- **Empty time gaps:** sparse emission (only emit buckets that saw at least one row).
- **Units:** unit-agnostic `i64` ticks inside the core (caller ensures `ts` and `bucket_len` match;
  schema format validation happens at the boundary).
- **Still open (C ABI):** pull/drain buffer (`algecat_drain_arrow`) vs. callback `on_tile` vs.
  opaque `algecat_tile_t` handles.

---

## Later Extensions (Rust / DataFusion)

- **Typed Rust builder:** wrap `algecat_graph_t` in phantom-typed handles (`Col<T>`, `Agg`, `Tile`)
  with trait bounds mirroring Zig's comptime `(op, T)` checks — no raw `node_id`s exposed.
- **Zero-copy Arrow output:** prefer `algecat_drain_arrow(plan, &out_schema, &out_array)` (with a
  `release` callback) over C `on_tile` callbacks so Rust can call `arrow_array::ffi::from_ffi` and
  return a native `RecordBatch`.
- **DataFusion adapters:** `Accumulator` / `GroupsAccumulator` over compiled `agg` nodes, plus a
  small translator mapping `AggregateFunctionExpr` (`sum`, `count`, `min`, `max`, `avg`,
  `var_pop`) and `date_bin` expressions straight into `col` / `agg` / `tile` nodes.

---

## Test Plan

- **Graph validation:** reject cycles, unknown `node_id`s, and unsupported `(op, col_type)` pairs.
- **Bucket invariants:** `bucket_start_ns` aligned via `@divFloor` (including negative timestamps),
  contiguous runs match bucket boundaries, total rows match batch length.
- **Boundary & cross-batch cases:** `length = 0`, single-row batch, bucket continuing across
  batches, batch spanning 3+ buckets, sparse gaps, and `flush`.
- **`ArrowArray.slice` safety:** `null_count == 0` stays `0`, `null_count > 0` becomes `-1`,
  `release == null`, poisoned values outside `[start, start + len)` never leak.
- **End-to-end monoid check:** tile a multi-batch nullable Arrow stream with `Fused(T, ops)`, merge
  all emitted tiles (including trailing partial tile), and verify equality against folding the
  whole stream directly.
