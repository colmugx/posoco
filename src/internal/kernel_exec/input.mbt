///|

///|
/// The initial input that drives a Run out of `Initializing`. Carries the
/// initial transcript seed (system prompt, user message, etc.) and the
/// catalog version to use.
#derive(Eq, Debug)
pub(all) struct StartPayload {
  initial_messages : Array[@kernel.Message]
  catalog_version : CatalogVersion
}

///|
/// A successful model step completion. Correlates to pending `CallModel` via `effect_id`.
/// `processed_messages` carries the transcript actually sent to the provider so the pump can write it back at commit boundary.
#derive(Eq, Debug)
pub(all) struct ModelCompletedPayload {
  effect_id : EffectId
  model_step_id : ModelStepId
  completion : @kernel.Completion
  processed_messages : Array[@kernel.Message]
}

///|
/// A failed model step. The reducer transitions to `Terminal(Failed)`.
#derive(Eq, Debug)
pub(all) struct ModelFailedPayload {
  effect_id : EffectId
  model_step_id : ModelStepId
  failure : @kernel.ModelFailure
}

///|
/// A successful or business-failed tool outcome. Runtime failures arrive as `ToolFailed`.
/// Correlates to pending `ExecuteTool` via `effect_id`; `call_id` must match.
#derive(Eq, Debug)
pub(all) struct ToolCompletedPayload {
  effect_id : EffectId
  call_id : @kernel.CallId
  tool_name : @kernel.ToolName
  arguments : Json
  outcome : @kernel.ToolOutcome
}

///|
/// Adapter runtime failure or kernel-invariant failure. Runtime → `ToolOutcome::RuntimeFailure`
/// and continues; invariant → `Terminal(Failed)`.
#derive(Eq, Debug)
pub(all) struct ToolFailedPayload {
  effect_id : EffectId
  call_id : @kernel.CallId
  tool_name : @kernel.ToolName
  arguments : Json
  reason : String
  /// Non-invariant → builds `RuntimeFailure` outcome.
  runtime : @kernel.ModelFailure?
  /// Invariant → transitions to `Terminal(Failed)`.
  invariant_failure : InvariantCategory?
}

///|
#derive(Eq, Debug)
pub(all) struct CancelRequestedPayload {
  detail : String?
}

///|
/// Deadline reached. Wins against queued completions.
#derive(Eq, Debug)
pub(all) struct DeadlineReachedPayload {
  detail : String
}

///|
/// External observation that a budget dimension was crossed.
#derive(Eq, Debug)
pub(all) struct BudgetExhaustedPayload {
  dimension : BudgetDimension
  consumed : Int32
  limit : Int32
}

///|
/// Suspend requested. Only legal from `AwaitingModel` with a single pending `CallModel`.
/// Drops the pending effect, emits `CancelOutstanding`, enters `Suspended`.
#derive(Eq, Debug)
pub(all) struct SuspendRequestedPayload {
  requirement : SuspensionRequirement
}

///|
/// Resume. Only legal from `Suspended`. Emits `RunResumed`, transitions to `ReadyForModel`.
#derive(Eq, Debug)
pub(all) struct ResumePayload {
  /// Opaque payload the host injects after resume.
  payload : Json
}

///|
/// Host-side transcript rewrite (pre-model hook chain, compact Replace).
/// The reducer is the sole transcript writer: pumps never mutate the
#derive(Eq, Debug)
pub(all) struct TranscriptRewritePayload {
  rewritten_messages : Array[@kernel.Message]
  reason : String
}

///|
/// A steer message accepted at a step boundary: one user message appended to
/// the transcript after a complete tool batch and before the next model step
/// is declared.
#derive(Eq, Debug)
pub(all) struct SteerAppendedPayload {
  message : @kernel.Message
  command_id : String
}

///|
/// Discriminator for RunInput variants. The reducer pattern-matches on this
/// in `reduce(state, input)`.
#derive(Eq, Debug)
pub(all) enum RunInput {
  Start(payload~ : StartPayload)
  ModelCompleted(payload~ : ModelCompletedPayload)
  /// A no-tool completion must leave room for pending step input.
  ModelCompletedContinue(payload~ : ModelCompletedPayload)
  ModelFailed(payload~ : ModelFailedPayload)
  ToolCompleted(payload~ : ToolCompletedPayload)
  ToolFailed(payload~ : ToolFailedPayload)
  CancelRequested(payload~ : CancelRequestedPayload)
  DeadlineReached(payload~ : DeadlineReachedPayload)
  BudgetExhausted(payload~ : BudgetExhaustedPayload)
  SuspendRequested(payload~ : SuspendRequestedPayload)
  Resume(payload~ : ResumePayload)
  TranscriptRewrite(payload~ : TranscriptRewritePayload)
  SteerAppended(payload~ : SteerAppendedPayload)
}

///|
fn RunInput::kind(self : RunInput) -> String {
  match self {
    Start(..) => "Start"
    ModelCompleted(..) => "ModelCompleted"
    ModelCompletedContinue(..) => "ModelCompletedContinue"
    ModelFailed(..) => "ModelFailed"
    ToolCompleted(..) => "ToolCompleted"
    ToolFailed(..) => "ToolFailed"
    CancelRequested(..) => "CancelRequested"
    DeadlineReached(..) => "DeadlineReached"
    BudgetExhausted(..) => "BudgetExhausted"
    SuspendRequested(..) => "SuspendRequested"
    Resume(..) => "Resume"
    TranscriptRewrite(..) => "TranscriptRewrite"
    SteerAppended(..) => "SteerAppended"
  }
}

///|
pub extend RunInput with Show::{to_string}

///|
pub impl Show for RunInput with fn to_string(self : RunInput) -> String {
  match self {
    Start(..) => "Start"
    ModelCompleted(payload~) =>
      "ModelCompleted(effect=\{payload.effect_id.to_int()})"
    ModelCompletedContinue(payload~) =>
      "ModelCompletedContinue(effect=\{payload.effect_id.to_int()})"
    ModelFailed(payload~) => "ModelFailed(effect=\{payload.effect_id.to_int()})"
    ToolCompleted(payload~) =>
      "ToolCompleted(effect=\{payload.effect_id.to_int()}, call=\{payload.call_id.to_string()})"
    ToolFailed(payload~) =>
      "ToolFailed(effect=\{payload.effect_id.to_int()}, call=\{payload.call_id.to_string()})"
    CancelRequested(..) => "CancelRequested"
    DeadlineReached(..) => "DeadlineReached"
    BudgetExhausted(payload~) =>
      "BudgetExhausted(\{payload.dimension.to_string()})"
    SuspendRequested(..) => "SuspendRequested"
    Resume(..) => "Resume"
    TranscriptRewrite(payload~) =>
      "TranscriptRewrite(\{payload.rewritten_messages.length()} messages, \{payload.reason})"
    SteerAppended(payload~) => "SteerAppended(command=\{payload.command_id})"
  }
}
