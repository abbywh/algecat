# Tiling Plan

Tiling turns timestamped batch streams into fixed time-bucketed partial monoid states ("tiles")
that can be merged, cached, or re-windowed across horizons (1h, 24h, 7d) without touching raw rows
again.

## 3-Stage Pipeline

```mermaid
graph LR
    A[Tile Producer] --> B[Combiners]
    B --> C[Reducers / Mergers]
```

1. **Tile Producer** — splits input rows into contiguous time-bucket runs according to
   `TileSpec`. Knows nothing about aggregates or window width.
2. **Combiners** *(built)* — fold each slice using `AggSpec` lowered to `Fused(T, ops)`.
3. **Reducers / Mergers** *(deferred)* — consume finished tiles and apply window bounds such as
   `max_width` (e.g. keep/fold the last 24 hourly tiles or 7 daily tiles).

---

## Core Specs (Zig)

```zig
pub const TileSpec = struct {
    bucket_len_ns: i64, // > 0 (time length of each tile)
};

pub const AggSpec = struct {
    op: Op,
    // later: col: usize,
};
```

- **`TileSpec`** is runtime: changing `bucket_len_ns` does not instantiate a new compiled type.
  Window width (`max_width`) lives on the **reducer/merger side**, not here.
- **`AggSpec`** is comptime: lowers straight to `Fused(T, ops)` (deduplicated `BaseOp`s, full
  SIMD via `src/kernels/laned.zig` and `src/kernels/count.zig`).
- Tiling composes around any combinator instead of adding `tiled_*` variants to `Op` / `BaseOp`.

### Internal Mechanics (owned by algecat)

- **Bucket key:** `bucket_start_ns = @divFloor(ts, bucket_len_ns) * bucket_len_ns`.
- **Cross-batch state:** tracks `current_bucket_start_ns: ?i64`. When a batch continues the same
  bucket, it folds into the current tile state; when the bucket advances, it emits the completed
  tile and resets the accumulator.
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

### Edge Cases to Settle Before Coding Stage 1

- **Ordering:** assume sorted timestamps per stream first (returning an error on regression), vs.
  emitting separate partial tiles for out-of-order rows and letting Stage 3 merge them by
  `bucket_start_ns`.
- **Null timestamps:** drop vs. return error.
- **Empty time gaps:** sparse emission (only emit buckets that saw at least one row).
- **Units:** `i64` nanoseconds (`timestamp[ns]`), or unit-agnostic `i64` ticks where caller keeps
  `ts` and `bucket_len` in matching units.

---

## C UX (`include/algecat.h`)

Callers declare `TileSpec` and `AggSpec` once, push timestamp + value Arrow arrays, and flush at
end-of-stream. Algecat owns bucketing, slicing, `null_count` / `release` safety, and resetting the
accumulator between tiles.

```c
typedef struct {
    int64_t bucket_len_ns; /* > 0 */
} algecat_tile_spec_t;

typedef struct {
    algecat_op_t op;
    /* later: size_t col; */
} algecat_agg_spec_t;

typedef void (*algecat_on_tile_fn)(
    int64_t bucket_start_ns,
    const algecat_tile_t *tile, /* open question: opaque state handle vs finalized struct */
    void *ctx
);

algecat_status_t algecat_tiler_create(
    algecat_tiler_t **out,
    const algecat_tile_spec_t *tile_spec,
    const algecat_agg_spec_t *agg_specs,
    size_t agg_count
);

algecat_status_t algecat_tiler_push_arrow(
    algecat_tiler_t *tiler,
    const struct ArrowSchema *ts_schema,
    const struct ArrowArray *ts_batch,
    const struct ArrowSchema *val_schema,
    const struct ArrowArray *val_batch,
    algecat_on_tile_fn on_tile,
    void *ctx
);

algecat_status_t algecat_tiler_flush(
    algecat_tiler_t *tiler,
    algecat_on_tile_fn on_tile,
    void *ctx
);

void algecat_tiler_destroy(algecat_tiler_t *tiler);
```

### Example

```c
algecat_tile_spec_t tile_spec = {
    .bucket_len_ns = 60LL * 1000 * 1000 * 1000, /* 1-minute tiles */
};

algecat_agg_spec_t agg_specs[] = {
    { .op = ALGECAT_OP_SUM },
    { .op = ALGECAT_OP_COUNT },
    { .op = ALGECAT_OP_MIN },
};

algecat_tiler_t *tiler = NULL;
algecat_tiler_create(&tiler, &tile_spec, agg_specs, 3);

for (size_t i = 0; i < batch_count; i++) {
    algecat_tiler_push_arrow(
        tiler,
        ts_schema, &ts_batches[i],
        val_schema, &val_batches[i],
        on_tile, ctx
    );
}

algecat_tiler_flush(tiler, on_tile, ctx);
algecat_tiler_destroy(tiler);
```

### Notes on the C/Rust boundary
- No manual slicing, `null_count` bookkeeping, or accumulator resets in caller code.
- `algecat_tile_t` lifetime is scoped to `on_tile` unless the caller clones/serializes it for a
  merger or store.
- Open decision: whether `on_tile` hands back an opaque `algecat_tile_t *` (composable with future
  mergers and serialization) or finalized values (or exposes a helper to finalize inside `on_tile`).
- Rust wrappers can implement `Drop` over `algecat_tiler_t` and pass Arrow arrays directly via
  `to_ffi` / `to_raw`.

---

## Later Extensions

- **Reducers / Mergers (Stage 3):** consume `Tile(C)` with `merge` and own window bounds such as
  `max_width` (two-stack monoid queue, ring buffers, or disk/KV sinks).
- **Multi-column `AggSpec`:** add `col: usize` once `RecordBatch` lands.

---

## Test Plan for Stage 1

- **Bucket invariants:** `bucket_start_ns` is aligned to `bucket_len_ns` (including negative
  timestamps via `@divFloor`), contiguous runs match bucket boundaries, total rows match batch
  length.
- **Boundary & cross-batch cases:** `length = 0`, single-row batch, bucket continuing across
  batches, batch spanning 3+ buckets, sparse gaps, and `flush`.
- **`ArrowArray.slice` safety:** `null_count == 0` stays `0`, `null_count > 0` becomes `-1`,
  `release == null`, poisoned values outside `[start, start + len)` never leak.
- **End-to-end monoid check:** tile a multi-batch nullable Arrow stream with `Fused(T, ops)`, merge
  all emitted tiles (including trailing partial tile), and verify equality against folding the
  whole stream directly.
