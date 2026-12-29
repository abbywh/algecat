# Tiling Plan

Tiling turns row/batch streams into fixed partial monoid states ("tiles" / panes / time buckets)
that can be merged, cached, or re-windowed later without touching raw rows again.

## 3-Stage Pipeline

```mermaid
graph LR
    A[Tile Producer] --> B[Combiners]
    B --> C[Mergers]
```

1. **Tile Producer** — slices logical input rows according to `TileSpec`. Knows nothing about
   aggregates.
2. **Combiners** *(built)* — fold each slice using `AggSpec` lowered to `Fused(T, ops)`.
3. **Mergers** *(deferred)* — consume finished tiles (two-stack monoid queue, hopping windows, or
   persisting tiles to a feature store).

---

## Core Specs (Zig)

```zig
pub const TileSpec = union(enum) {
    row_count: struct { tile_len: u64 },
    // later: time_bucket: struct { bucket_len: i64 },
};

pub const AggSpec = struct {
    op: Op,
    // later: col: usize,
};
```

- **`AggSpec`** is comptime: lowers straight to `Fused(T, ops)` (deduplicated `BaseOp`s, full
  SIMD via `src/kernels/laned.zig` and `src/kernels/count.zig`).
- **`TileSpec`** stays runtime: changing `tile_len` does not instantiate a new compiled type.
- Tiling composes around any combinator instead of adding `tiled_*` variants to `Op` / `BaseOp`.

### Internal Mechanics (owned by algecat)

- **Cross-batch state:** tracks `tile_id` and `filled` (`0 <= filled < tile_len`). With
  `tile_len = 10`, feeding `7` rows then `6` rows yields:
  - tile `0`: rows `[0, 7)` from batch 1 + rows `[0, 3)` from batch 2 (emits complete)
  - tile `1`: rows `[3, 6)` from batch 2 (partial until next batch or `flush`)
- **Zero-copy Arrow slicing:** `ArrowArray.slice(start, len)` adjusts `offset` and `length`, sets
  **`null_count = if (parent.null_count == 0) 0 else -1`** (parent's positive count is invalid for
  a sub-slice), and sets **`release = null`** (parent keeps ownership).
- **Row-frame windows** fall out when `tile_len = 1`.
- **Empty batches** (`length == 0`) are no-ops.

```zig
pub fn Tile(comptime C: type) type {
    return struct {
        tile_id: u64,
        state: C,
    };
}
```

---

## C UX (`include/algecat.h`)

Callers declare `TileSpec` and `AggSpec` once, push Arrow batches, and flush at end-of-stream.
Algecat owns slicing, `null_count` / `release` safety, and resetting the accumulator between tiles.

```c
typedef enum {
    ALGECAT_TILE_ROW_COUNT = 0,
    /* later: ALGECAT_TILE_TIME_BUCKET = 1, */
} algecat_tile_kind_t;

typedef struct {
    algecat_tile_kind_t kind;
    uint64_t tile_len;
} algecat_tile_spec_t;

typedef struct {
    algecat_op_t op;
    /* later: size_t col; */
} algecat_agg_spec_t;

typedef void (*algecat_on_tile_fn)(
    uint64_t tile_id,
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
    const struct ArrowSchema *schema,
    const struct ArrowArray *batch,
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
    .kind = ALGECAT_TILE_ROW_COUNT,
    .tile_len = 1000,
};

algecat_agg_spec_t agg_specs[] = {
    { .op = ALGECAT_OP_SUM },
    { .op = ALGECAT_OP_COUNT },
    { .op = ALGECAT_OP_MIN },
};

algecat_tiler_t *tiler = NULL;
algecat_tiler_create(&tiler, &tile_spec, agg_specs, 3);

for (size_t i = 0; i < batch_count; i++) {
    algecat_tiler_push_arrow(tiler, schema, &batches[i], on_tile, ctx);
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

- **Mergers (Stage 3):** consume `Tile(C)` with `merge` — two-stack monoid queue (amortized O(1)
  slides without subtraction), hopping rings, or disk/KV sinks.
- **`TimeTiler`:** adds `.time_bucket` to `TileSpec` with a timestamp column; still needs decisions
  for out-of-order/late timestamps, null timestamps, and empty gaps between buckets.
- **Multi-column `AggSpec`:** add `col: usize` once `RecordBatch` lands.

---

## Test Plan for Stage 1

- **Partition invariants:** contiguous row ranges, `len >= 1`, total rows match batch length,
  `tile_id` advances strictly when a tile completes.
- **Boundary & cross-batch cases:** `tile_len = 1`, `length = 0`, `length < tile_len`, exact
  multiples, batches spanning 3+ tiles, single tile split across multiple batches, and `flush`.
- **`ArrowArray.slice` safety:** `null_count == 0` stays `0`, `null_count > 0` becomes `-1`,
  `release == null`, poisoned values outside `[start, start + len)` never leak.
- **End-to-end monoid check:** tile a multi-batch nullable Arrow stream with `Fused(T, ops)`, merge
  all emitted tiles (including trailing partial tile), and verify equality against folding the
  whole stream directly.
