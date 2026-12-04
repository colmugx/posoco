///|

///|
/// Return value of `HostRuntime::call_model` and `ModelPort::chat`. Bundles
/// the model completion with the processed message tree.
///
/// The pump ALWAYS replaces the transcript body with `processed_messages`,
/// then appends `completion` as the new assistant entry.
#derive(Eq)
pub(all) struct ModelCallResult {
  /// The assistant completion returned by the provider.
  completion : Completion
  /// The messages the modelport sent to the provider, after any
  /// provider-specific preprocessing (e.g. DeepSeek dynamic tool-result
  /// removal). Always present — when the modelport performed no preprocessing
  /// it returns the input messages unchanged.
  processed_messages : Array[Message]
}

///|
/// How posoco applies the result of `ModelPort::compact`.
#derive(Eq)
pub(all) enum CompactMode {
  /// New thread with `parent_thread_id` lineage; original thread preserved.
  NewThread
  /// Replace current session body in place; no new session created.
  Replace
}

///|
pub extend CompactMode with Show::{to_string}

///|
pub impl Show for CompactMode with fn to_string(self : CompactMode) -> String {
  match self {
    NewThread => "NewThread"
    Replace => "Replace"
  }
}

///|
/// Return value of `ModelPort::compact`.
#derive(Eq)
pub(all) struct CompactResult {
  compacted_messages : Array[Message]
  mode : CompactMode
}

///|
/// What triggered a compact. Advisory — modelport may ignore.
#derive(Eq, Debug)
pub(all) enum CompactTrigger {
  Auto
  Manual
}

///|
pub extend CompactTrigger with Show::{to_string}

///|
pub impl Show for CompactTrigger with fn to_string(self : CompactTrigger) -> String {
  match self {
    Auto => "Auto"
    Manual => "Manual"
  }
}
