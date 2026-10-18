//! Operations that can appear in a dataflow graph.

use std::time::Duration;

/// Identifies a registered function used by a call, filter, or group reduce.
/// The function registry can map this ID to a local transform or an external
/// service handler.
pub type FunctionId = usize;

/// Short alias for function IDs.
pub type FnId = FunctionId;

/// Identifies an aggregation used by a reduce operation.
pub type AggId = usize;

/// Identifies an input source read by a scan operation.
pub type SourceId = usize;

/// Identifies another node in the graph.
pub type DepId = usize;

/// Identifies a field selected from a source/map
pub type FieldId = usize;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowSpec {
    pub size: Duration, // how big the window is
    pub step: Duration, // how often we update the window
    pub strategy: WindowStrategy,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WindowStrategy {
    Sawtooth,
    Hopping, // PITC kind of sucks, so maybe let's leave it out.
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Op {
    Scan {
        source: SourceId,
    }, // should be something like catalyst util
    Filter {
        pred: FnId,
    }, //should be something like catalyst util
    /// Invokes a registered function with fields from the input row.
    ///
    /// The function registry determines whether this is a local model
    /// transform or an external service fetch. `event_time` supports
    /// time-aware lookups such as Hiona's `extWithTimeFun`; transforms can
    /// leave it as `None`. The function's returned fields become this node's
    /// output.
    FunctionCall {
        function: FunctionId,
        args: Vec<FieldId>,
        event_time: Option<FieldId>,
    },
    /// Reduces all input rows with an associative aggregation.
    Reduce {
        agg: AggId,
    },
    /// Groups input rows by `key`, then aggregates each group.
    GroupReduce {
        key: Vec<FieldId>,
        agg: Vec<AggId>,
        time: FieldId,
        window_spec: WindowSpec,
    },

    // TODO support external
    /// Combines this node's input with the input from another graph node.
    Zip {
        other: DepId,
    },
}
