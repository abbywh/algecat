use crate::core::ops::{Aggregator, Row, RowAggregator};

/// Counts input values. Its output is a monoidal `usize` count.
#[derive(Debug, Clone, Copy, Default)]
pub struct Count;

impl<Input> Aggregator<Input> for Count {
    type Output = usize;

    fn lift(&self, _input: &Input) -> usize {
        1
    }
}

impl<R: Row> RowAggregator<R> for Count {
    type Output = usize;

    fn apply_to_row(&self, _row: &R) -> usize {
        1
    }
}
