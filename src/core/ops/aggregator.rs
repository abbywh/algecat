use crate::core::ops::monoid::Monoid;
use crate::core::ops::strategy::{AggregationStrategy, Fold};

/// An aggregation that lifts individual column values into mergeable state.
pub trait Aggregator<Input> {
    type Output: Monoid;

    fn lift(&self, input: &Input) -> Self::Output;

    /// Aggregates a whole column using the output monoid.
    fn apply_to_column(&self, column: &[Input]) -> Self::Output {
        self.apply_to_column_with(column, &Fold)
    }

    /// Applies an explicit strategy to a column, such as a sequential fold or
    /// a future parallel/partitioned strategy.
    fn apply_to_column_with<S: AggregationStrategy>(
        &self,
        column: &[Input],
        strategy: &S,
    ) -> Self::Output {
        strategy.aggregate(column, |value| self.lift(value))
    }
}
