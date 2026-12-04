///|

///|
/// Identifier for a single model step within a Run. Monotonic per Run; the
/// reducer allocates these (the reducer is allowed to do arithmetic, just not
/// IO/time). Each `CallModel` effect carries the model-step id it belongs to.
#derive(Eq, Debug)
pub(all) struct ModelStepId {
  value : Int32
}

///|
fn ModelStepId::first() -> ModelStepId {
  { value: 1, }
}

///|
fn ModelStepId::next(self : ModelStepId) -> ModelStepId {
  { value: self.value + 1, }
}

///|
pub fn ModelStepId::to_int(self : ModelStepId) -> Int32 {
  self.value
}

///|
pub impl Show for ModelStepId with fn to_string(self : ModelStepId) -> String {
  "ModelStepId(\{self.value})"
}

///|
/// Monotonic sequence counter for KernelEvents. Allocated by the reducer.
#derive(Eq, Debug)
pub(all) struct EventSequence {
  value : Int32
}

///|
fn EventSequence::initial() -> EventSequence {
  { value: 0, }
}

///|
fn EventSequence::next(self : EventSequence) -> EventSequence {
  { value: self.value + 1, }
}

///|
fn EventSequence::to_int(self : EventSequence) -> Int32 {
  self.value
}

///|
/// Budget dimensions tracked per Run. `Int?` → `None` means unbounded.
/// The reducer increments consumed counters as it declares effects.
#derive(Eq, Debug)
pub(all) struct Budget {
  /// Limit. `None` = unbounded.
  max_model_steps : Int32?
  /// Limit. `None` = unbounded.
  max_tool_rounds : Int32?
  /// Limit. `None` = unbounded.
  max_tool_calls : Int32?
  /// Limit. `None` = unbounded.
  max_total_tokens : Int32?
}

///|
/// Default budget: only `max_tool_rounds` is bounded, at a conservative 32.
/// All other dimensions are unbounded. Products with stronger safety limits
/// must use `Budget::bounded` at composition.
pub fn Budget::default_run() -> Budget {
  {
    max_model_steps: None,
    max_tool_rounds: Some(32),
    max_tool_calls: None,
    max_total_tokens: None,
  }
}

///|
/// Per-Run consumed counters. Incremented by the reducer as it declares effects.
#derive(Eq, Debug)
pub(all) struct BudgetConsumed {
  /// `CallModel` effects declared so far.
  model_steps : Int32
  /// Tool batches completed (model completion with N tool calls = 1 round).
  tool_rounds : Int32
  /// `ExecuteTool` effects declared so far.
  tool_calls : Int32
  /// Observed `Usage.total_tokens`. 0 while unknown; reducer must not terminate
  /// on a token budget with unverified consumption.
  observed_total_tokens : Int32
  /// Whether any model step reported verified token usage.
  any_usage_verified : Bool
  /// Context occupancy reported by the LATEST model step: its `total_tokens`,
  /// or `input_tokens + output_tokens` when both are reported. `None` when
  /// no computable reading exists yet or the transcript was just rewritten.
  /// Run-wide `max_total_tokens` keeps using the cumulative total above;
  /// auto-compact compares only this latest occupancy against the window, so
  /// several large-but-far-from-full calls cannot sum into a false trigger.
  last_context_tokens : Int32?
}

///|
fn BudgetConsumed::zero() -> BudgetConsumed {
  let z = @proof_budget.budget_consumed_zero()
  {
    model_steps: z.model_steps,
    tool_rounds: z.tool_rounds,
    tool_calls: z.tool_calls,
    observed_total_tokens: z.observed_total_tokens,
    any_usage_verified: z.any_usage_verified,
    last_context_tokens: z.last_context_tokens,
  }
}

///|
fn BudgetConsumed::exceeded(
  self : BudgetConsumed,
  limit : Budget,
) -> BudgetState {
  let res = @proof_budget.check_exceeded(
    {
      model_steps: self.model_steps,
      tool_rounds: self.tool_rounds,
      tool_calls: self.tool_calls,
      observed_total_tokens: self.observed_total_tokens,
      any_usage_verified: self.any_usage_verified,
      last_context_tokens: self.last_context_tokens,
    },
    {
      max_model_steps: limit.max_model_steps,
      max_tool_rounds: limit.max_tool_rounds,
      max_tool_calls: limit.max_tool_calls,
      max_total_tokens: limit.max_total_tokens,
    },
  )
  match res {
    WithinBudget => WithinBudget
    Exceeded(ModelSteps) => Exceeded(ModelSteps)
    Exceeded(ToolRounds) => Exceeded(ToolRounds)
    Exceeded(ToolCalls) => Exceeded(ToolCalls)
    Exceeded(TotalTokens) => Exceeded(TotalTokens)
    UnknownUsage(ModelSteps) => UnknownUsage(ModelSteps)
    UnknownUsage(ToolRounds) => UnknownUsage(ToolRounds)
    UnknownUsage(ToolCalls) => UnknownUsage(ToolCalls)
    UnknownUsage(TotalTokens) => UnknownUsage(TotalTokens)
  }
}

///|
#derive(Eq, Debug)
pub enum BudgetState {
  WithinBudget
  Exceeded(BudgetDimension)
  /// Budget exists but no verified observation. Reducer MUST NOT terminate on this.
  UnknownUsage(BudgetDimension)
}

///|
pub impl Show for BudgetState with fn to_string(self : BudgetState) -> String {
  match self {
    WithinBudget => "WithinBudget"
    Exceeded(d) => "Exceeded(\{d.to_string()})"
    UnknownUsage(d) => "UnknownUsage(\{d.to_string()})"
  }
}

///|
#derive(Eq, Debug)
pub(all) enum BudgetDimension {
  ModelSteps
  ToolRounds
  ToolCalls
  TotalTokens
}

///|
pub impl Show for BudgetDimension with fn to_string(self : BudgetDimension) -> String {
  match self {
    ModelSteps => "max_model_steps"
    ToolRounds => "max_tool_rounds"
    ToolCalls => "max_tool_calls"
    TotalTokens => "max_total_tokens"
  }
}
