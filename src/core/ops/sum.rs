use crate::core::ops::{Aggregator, Row, RowAggregator, SumValue};

/// Sum a numeric column, or a selected numeric field from a row.
#[derive(Debug, Clone, Copy, Default)]
pub struct Sum;

impl<T: SumValue> Aggregator<T> for Sum {
    type Output = T;
    fn lift(&self, input: &T) -> T {
        *input
    }
}

impl<R> RowAggregator<R> for Sum
where
    R: Row,
    R::Value: SumValue,
{
    type Output = R::Value;
    fn apply_to_row(&self, row: &R) -> R::Value {
        row.value().copied().unwrap_or_else(R::Value::zero)
    }
}
