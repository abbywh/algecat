use std::collections::BTreeMap;
use std::ops::Add;

/// A value with an associative combine operation and an identity value.
pub trait Monoid: Sized {
    fn empty() -> Self;
    fn combine(self, other: Self) -> Self;
}

/// Numeric values supported by sum aggregations.
pub trait SumValue: Copy + Add<Output = Self> {
    fn zero() -> Self;
}

macro_rules! sum_values {
    ($($ty:ty),* $(,)?) => { $(impl SumValue for $ty { fn zero() -> Self { 0 as $ty } })* };
}
sum_values!(i8, i16, i32, i64, i128, isize, u8, u16, u32, u64, u128, usize, f32, f64);

impl<T: SumValue> Monoid for T {
    fn empty() -> Self {
        T::zero()
    }
    fn combine(self, other: Self) -> Self {
        self + other
    }
}

impl<K: Ord, V: Monoid> Monoid for BTreeMap<K, V> {
    fn empty() -> Self {
        BTreeMap::new()
    }
    fn combine(mut self, other: Self) -> Self {
        for (key, value) in other {
            match self.entry(key) {
                std::collections::btree_map::Entry::Occupied(mut entry) => {
                    let current = std::mem::replace(entry.get_mut(), V::empty());
                    *entry.get_mut() = current.combine(value);
                }
                std::collections::btree_map::Entry::Vacant(entry) => {
                    entry.insert(value);
                }
            }
        }
        self
    }
}
