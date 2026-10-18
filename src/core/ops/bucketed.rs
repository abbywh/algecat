use std::collections::BTreeMap;

use crate::core::ops::{Aggregator, Row, RowAggregator};

/// Groups rows by their key and combines the inner aggregator's state in each
/// bucket. Both the per-bucket state and the resulting map are monoids.
#[derive(Debug, Clone, Copy, Default)]
pub struct Bucketed<A>(pub A);

impl<A> Bucketed<A> {
    pub fn new(aggregator: A) -> Self {
        Self(aggregator)
    }
}

impl<R, A> Aggregator<R> for Bucketed<A>
where
    R: Row,
    R::Key: Ord + Clone,
    A: Aggregator<R::Value>,
{
    type Output = BTreeMap<R::Key, A::Output>;

    fn lift(&self, row: &R) -> Self::Output {
        match (row.key(), row.value()) {
            (Some(key), Some(value)) => BTreeMap::from([(key.clone(), self.0.lift(value))]),
            _ => BTreeMap::new(),
        }
    }
}

impl<R, A> RowAggregator<R> for Bucketed<A>
where
    R: Row,
    R::Key: Ord + Clone,
    A: Aggregator<R::Value>,
{
    type Output = BTreeMap<R::Key, A::Output>;

    fn apply_to_row(&self, row: &R) -> Self::Output {
        self.lift(row)
    }
}
