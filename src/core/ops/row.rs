use crate::core::ops::monoid::Monoid;

/// A row exposes its key and value fields to row-oriented operations.
pub trait Row {
    type Key;
    type Value;

    fn key(&self) -> Option<&Self::Key>;
    fn value(&self) -> Option<&Self::Value>;
}

/// Row-oriented route, separate so multiple row representations can opt in.
pub trait RowAggregator<R: Row> {
    type Output: Monoid;
    fn apply_to_row(&self, row: &R) -> Self::Output;
}

macro_rules! scalar_rows {
    ($($ty:ty),* $(,)?) => {
        $(impl Row for $ty {
            type Key = ();
            type Value = $ty;
            fn key(&self) -> Option<&Self::Key> { None }
            fn value(&self) -> Option<&Self::Value> { Some(self) }
        })*
    };
}
scalar_rows!(i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, f32, f64);

impl<K, V> Row for (K, V) {
    type Key = K;
    type Value = V;
    fn key(&self) -> Option<&K> {
        Some(&self.0)
    }
    fn value(&self) -> Option<&V> {
        Some(&self.1)
    }
}
