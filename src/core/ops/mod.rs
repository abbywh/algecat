//! Composable operations for column and row aggregation.

mod aggregator;
mod bucketed;
mod count;
mod monoid;
mod row;
mod strategy;
mod sum;

pub use aggregator::Aggregator;
pub use bucketed::Bucketed;
pub use count::Count;
pub use monoid::{Monoid, SumValue};
pub use row::{Row, RowAggregator};
pub use strategy::{AggregationStrategy, Fold};
pub use sum::Sum;
