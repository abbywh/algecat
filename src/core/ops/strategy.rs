use crate::core::ops::Monoid;

/// Controls how lifted values are accumulated into a monoidal state.
pub trait AggregationStrategy {
    fn aggregate<Input, State, Lift>(&self, input: &[Input], lift: Lift) -> State
    where
        State: Monoid,
        Lift: FnMut(&Input) -> State;
}

/// Sequential strategy that combines each lifted value into one state.
#[derive(Debug, Clone, Copy, Default)]
pub struct Fold;

impl AggregationStrategy for Fold {
    fn aggregate<Input, State, Lift>(&self, input: &[Input], mut lift: Lift) -> State
    where
        State: Monoid,
        Lift: FnMut(&Input) -> State,
    {
        input
            .iter()
            .map(&mut lift)
            .fold(State::empty(), Monoid::combine)
    }
}
