///|

///|
/// Canonical content block. `Text` is the common case; `Image` carries a
/// stable media-type identifier plus opaque payload data (base64, URL, or an
/// adapter-managed handle — the Kernel does not interpret it).
#derive(Eq, Debug)
pub(all) enum Content {
  Text(String)
  Image(media_type~ : String, data~ : String)
}

///|
/// Stable identifier for a single tool call requested by the assistant. The
/// reducer and scheduler only ever compare/store this string; it is opaque to
/// the Kernel and is produced by the model adapter or by the host.
#derive(Eq, Hash, Debug)
pub(all) struct CallId {
  value : String
}

///|
/// Construct a `CallId`. Empty strings are rejected — an empty id would make
/// correlation ambiguous. The Kernel invariant treats a missing/empty call id
/// in a streamed completion as `ModelParseFailure`, not as a usable call.
pub fn CallId::checked(value : String) -> Result[CallId, String] {
  if value == "" {
    Err("CallId must be non-empty")
  } else {
    Ok({ value, })
  }
}

///|
/// Internal constructor used by Kernel tests and by callers that have already
/// validated the string. Production callers should prefer `CallId::checked` and
/// handle the typed rejection.
#inline
pub fn CallId::unchecked(value : String) -> CallId {
  { value, }
}

///|
#inline
pub fn CallId::to_string(self : CallId) -> String {
  self.value
}

///|
/// A tool name as it appears in the catalog (call-visible name). The Kernel
/// uses this only for lookup in the catalog snapshot; it never re-parses or
/// re-normalizes it.
#derive(Eq, Hash, Debug)
pub(all) struct ToolName {
  value : String
}

///|
pub fn ToolName::checked(value : String) -> Result[ToolName, String] {
  if value == "" {
    Err("ToolName must be non-empty")
  } else {
    Ok({ value, })
  }
}

///|
pub fn ToolName::unchecked(value : String) -> ToolName {
  { value, }
}

///|
pub fn ToolName::to_string(self : ToolName) -> String {
  self.value
}

///|
/// Tool arguments as parsed JSON. Any `ToolCall` reaching the scheduler has
/// well-formed, schema-valid arguments; malformed streamed JSON on a normal
/// finish is tracked on `Completion.malformed_tool_call_ids` and pre-rejected
/// by the reducer as `NotExecuted(MalformedArguments)` before execution.
#derive(Eq, Debug)
pub(all) struct ToolCall {
  call_id : CallId
  name : ToolName
  arguments : Json
}

///|
/// Reasoning trace produced by the assistant (e.g. DeepSeek deepseek-reasoner
/// chain-of-thought, OpenAI o-series reasoning content). The Kernel never
/// interprets the content; it stores and replays it. `None` means the assistant
/// produced no reasoning for this step.
///
/// `raw` is a provider-defined replay payload: OpenAI Responses API
/// reasoning items must be replayed verbatim when the host manually manages
/// conversation state (per the official reasoning guide), so the adapter
/// stores the raw items here. The kernel never interprets it; providers that
/// replay plain `content` text (DeepSeek, Kimi, OpenAI-compatible) leave it
/// `None`.
#derive(Eq, Debug)
pub(all) struct Reasoning {
  content : String
  raw : Json?
}

///|
// Proof-side token model: no contract inspects message internals; the int
// mapping is a trusted opaque bridge. A future spec that reasons about
// message order or contents needs a real sequence model here first.
#derive(Eq, Debug)
pub(all) enum Message {
  SystemMessage(content~ : Array[Content])
  UserMessage(content~ : Array[Content])
  AssistantMessage(
    content~ : Array[Content],
    tool_calls~ : Array[ToolCall],
    reasoning~ : Reasoning?,
    finish_reason~ : FinishReason,
  )
  ToolMessage(call_id~ : CallId, tool_name~ : ToolName, outcome~ : ToolOutcome)
}

///|
/// Why the assistant finished a step. It is owned by the assistant message
///.
///
/// `Length` is preserved as a distinct variant because the reducer must NOT
/// emit `ExecuteTool` effects after a length-truncated completion, even if the
/// provider tried to stream partial tool calls.
#derive(Eq, Debug)
pub(all) enum FinishReason {
  Stop
  Length
  ToolCalls
  Other(String)
}

///|
pub extend FinishReason with Show::{to_string}

///|
pub impl Show for FinishReason with fn to_string(self : FinishReason) -> String {
  match self {
    Stop => "Stop"
    Length => "Length"
    ToolCalls => "ToolCalls"
    Other(s) => "Other(\{s})"
  }
}

///|
/// Discriminator for a rejected model or child tool call. No provider started
/// for this outcome.
///
/// - `UnknownTool`: the requested tool name is not present in the catalog
///   operation snapshot.
/// - `NotOffered`: the name exists, but its captured exposure does not allow
///   this entry point. No provider was called, including after hook rewrites.
/// - `OwnerNotAllowed`: the caller manifest did not declare the target owner.
/// - `InvocationLimit`: a child would exceed the shared call budget or depth.
/// - `PolicyConflict`: a child needs stronger isolation than its parent's slot.
/// - `SchemaMismatch`: the arguments parsed successfully but failed
///   validation against the tool's input schema. The diagnostic carries a safe
///   JSON path and type expectation; it never includes the raw argument
///   payload.
/// - `RejectedByHook`: a `PipelineHook::before_tool` returned `Reject`; the call
///   was never dispatched and `reason` is the hook's steering text fed
///   back to the model.
/// - `Revoked`: the target is still present in the caller's captured catalog,
///   but the contributing version that supplied it was hard-withdrawn. The
///   provider was never entered, so this is neither an unknown tool nor a
///   business failure.
/// - `SupersededByMessage`: the call was still pending when the host committed
///   a message that replaced the in-flight turn (steer/interrupt ownership).
///   No provider was entered for this call; the model replans from the
///   appended message instead of a tool result.
///
/// - `MalformedArguments`: streamed tool-call arguments on a normal finish were
///   not valid JSON; the raw payload is omitted and top-level `required` fields
///   are included so the model can retry with valid JSON. Length-truncated
///   streams still fail with `ModelParseFailure`.
#derive(Eq, Debug)
pub(all) enum NotExecutedReason {
  UnknownTool
  NotOffered
  OwnerNotAllowed
  InvocationLimit
  PolicyConflict
  Revoked
  SupersededByMessage
  SchemaMismatch(
    json_path~ : String,
    expected~ : String,
    actual~ : String,
    required~ : Array[String],
  )
  MalformedArguments(detail~ : String, required~ : Array[String])
  RejectedByHook(reason~ : String)
}

///|
pub extend NotExecutedReason with Show::{output}

///|
pub impl Show for NotExecutedReason with fn to_string(self : NotExecutedReason) -> String {
  match self {
    UnknownTool => "UnknownTool"
    NotOffered => "NotOffered"
    OwnerNotAllowed => "OwnerNotAllowed"
    InvocationLimit => "InvocationLimit"
    PolicyConflict => "PolicyConflict"
    Revoked => "Revoked"
    SupersededByMessage => "SupersededByMessage"
    SchemaMismatch(json_path~, expected~, actual~, required~) =>
      if required.is_empty() {
        "SchemaMismatch(path=\{json_path}, expected=\{expected}, actual=\{actual})"
      } else {
        let req = required.join(", ")
        "SchemaMismatch(path=\{json_path}, expected=\{expected}, actual=\{actual}, required=[\{req}])"
      }
    MalformedArguments(detail~, required~) =>
      if required.is_empty() {
        "MalformedArguments(\{detail})"
      } else {
        let req = required.join(", ")
        "MalformedArguments(\{detail}, required=[\{req}])"
      }
    RejectedByHook(reason~) => "RejectedByHook(\{reason})"
  }
}

///|
/// Model-facing, actionable explanation of why a tool call was not executed.
/// Never includes raw argument payloads or untrusted identifiers.
pub fn NotExecutedReason::explain(
  self : NotExecutedReason,
  tool_name? : String,
) -> String {
  let target = match tool_name {
    Some(name) if name != "" => "Tool '\{name}'"
    _ => "Tool call"
  }
  match self {
    UnknownTool =>
      "\{target} was not executed: unknown tool name. Check the available tools and retry with a valid tool name."
    NotOffered =>
      "\{target} was not executed: tool is not currently offered for direct invocation."
    OwnerNotAllowed =>
      "\{target} was not executed: caller is not permitted to invoke this tool's owner."
    InvocationLimit =>
      "\{target} was not executed: nested tool invocation limit or depth exceeded."
    PolicyConflict =>
      "\{target} was not executed: child tool requires stronger isolation than its parent scope allows."
    Revoked =>
      "\{target} was not executed: tool capability was revoked before execution."
    SupersededByMessage =>
      "\{target} was not executed: superseded by a newer user message."
    SchemaMismatch(json_path~, expected~, actual~, required~) => {
      let req_hint = if required.is_empty() {
        ""
      } else {
        " Required fields: [" + required.join(", ") + "]."
      }
      "\{target} was not executed: invalid arguments at \{json_path} (\{actual}; expected \{expected}).\{req_hint} Fix the arguments and retry."
    }
    MalformedArguments(detail~, required~) => {
      let req_hint = if required.is_empty() {
        ""
      } else {
        " Required fields: [" + required.join(", ") + "]."
      }
      "\{target} was not executed: malformed JSON arguments (\{detail}).\{req_hint} Provide a valid JSON object matching the tool schema and retry."
    }
    RejectedByHook(reason~) =>
      "\{target} was not executed: rejected by policy hook (\{reason})."
  }
}

///|
/// Outcome of a single tool invocation.
///
/// Variants:
/// - `Success`: tool ran and returned structured data. `content` is the
///   plain-text result sent to the model by the built-in adapters and used
///   for transcripts. `structured` is an optional machine-readable payload
///   preserved in the kernel transcript, `TurnEvent::ToolCallSucceeded`, and
///   session snapshots for observers/UIs; the built-in adapters do not send
///   it to the model. Structured objects follow a reserved `summary : String`
///   field convention for one-line UI summaries.
/// - `SuccessWithAttachments`: like `Success`, plus media attachments
///   (images today) carried as content blocks. Adapters that cannot express
///   attachments on the wire downgrade them explicitly — never a silent
///   drop.
/// - `ToolReportedError`: tool ran and reported a business-level failure. The
///   Run continues; the failure is fed back to the model as a normal tool
///   message.
/// - `RuntimeFailure`: tool did not run to completion — adapter raised a
///   `RuntimeError`. Still non-terminal for the Run.
/// - `NotExecuted`: model requested a tool that was not executed (unknown name,
///   parseable-but-schema-invalid args, or a `before_tool` hook rejection). The
///   original call id is preserved so the model can correlate the feedback.
///
/// There is deliberately no boolean `is_error` field here. The variant tag IS
/// the error status.
#derive(Eq, Debug)
pub(all) enum ToolOutcome {
  Success(content~ : String, structured~ : Json?)
  SuccessWithAttachments(
    content~ : String,
    structured~ : Json?,
    attachments~ : Array[Content],
  )
  ToolReportedError(content~ : String, structured~ : Json?)
  RuntimeFailure(error_category~ : String, message~ : String)
  NotExecuted(reason~ : NotExecutedReason, original_call_id~ : CallId)
}

///|
/// Whether the outcome represents a non-success path (any variant other than
/// `Success`). Product adapters may use this for presentation, while canonical
/// control flow pattern-matches the outcome exhaustively.
pub fn ToolOutcome::is_failure(self : ToolOutcome) -> Bool {
  match self {
    Success(..) => false
    SuccessWithAttachments(..) => false
    _ => true
  }
}

///|
/// Single-line summary that excludes raw payloads. Used by `Show` and by any
/// debug/log surface, so that prompts and tool arguments never leak.
pub fn ToolOutcome::summary(self : ToolOutcome) -> String {
  match self {
    Success(content~, structured~) =>
      "Success(\{content.length()} chars, structured=\{structured is Some(_)})"
    SuccessWithAttachments(content~, structured~, attachments~) =>
      "SuccessWithAttachments(\{content.length()} chars, attachments=\{attachments.length()}, structured=\{structured is Some(_)})"
    ToolReportedError(content~, ..) =>
      "ToolReportedError(\{content.length()} chars)"
    RuntimeFailure(error_category~, message~) =>
      "RuntimeFailure(\{error_category}, \{safe_outcome_label(message)})"
    NotExecuted(reason~, original_call_id~) => {
      let reason_summary = match reason {
        RejectedByHook(..) => "RejectedByHook"
        _ => reason.to_string()
      }
      "NotExecuted(\{reason_summary}, call_id=\{original_call_id.to_string()})"
    }
  }
}

///|
pub extend ToolOutcome with Show::{to_string}

///|
pub impl Show for ToolOutcome with fn to_string(self : ToolOutcome) -> String {
  self.summary()
}

///|
/// The failure payload carried by `TurnEvent::ToolCallFailed`. Splits the
/// two failure shapes that `ToolOutcome` folds into one outcome family:
/// a business-level error reported by the tool itself (fed back to the
/// model as a normal tool message) versus an adapter/runtime failure
/// (the tool did not run to completion).
#derive(Eq, Debug)
pub(all) enum ToolFailure {
  ReportedError(content~ : String, structured~ : Json?)
  Runtime(category~ : String, message~ : String)
}

///|
/// Single-line summary that excludes raw payloads, mirroring
/// `ToolOutcome::summary` discipline.
pub fn ToolFailure::summary(self : ToolFailure) -> String {
  match self {
    ReportedError(content~, structured~) =>
      "ReportedError(\{content.length()} chars, structured=\{structured is Some(_)})"
    Runtime(category~, message~) =>
      "Runtime(\{category}, \{safe_outcome_label(message)})"
  }
}

///|
fn safe_outcome_label(value : String) -> String {
  let chars : Array[Char] = []
  let mut truncated = false
  for char in value {
    if chars.length() >= 64 {
      truncated = true
      break
    }
    match char {
      '\n' | '\r' => chars.push(' ')
      other => chars.push(other)
    }
  }
  let label = String::from_array(chars)
  if truncated {
    label + "...(truncated)"
  } else {
    label
  }
}

///|
// Proof-side token model: phase_inv carries the transcript opaquely; the
// int mapping is a trusted opaque bridge (see state_proof.mbtp).
#derive(Eq, Debug)
pub(all) struct Transcript {
  messages : Array[Message]
}

///|
pub fn Transcript::empty() -> Transcript {
  { messages: [], }
}

///|
pub fn Transcript::from_array(messages : Array[Message]) -> Transcript {
  // Defensive copy: the transcript must be reducer-owned. Callers that pass
  // an array they continue to mutate will not affect this transcript.
  { messages: messages.copy(), }
}

///|
/// Returns a new transcript with `message` appended. The original transcript
/// is not mutated.
pub fn Transcript::append(self : Transcript, message : Message) -> Transcript {
  let next = self.messages.copy()
  next.push(message)
  { messages: next, }
}

///|
/// Returns the number of messages.
#inline
pub fn Transcript::length(self : Transcript) -> Int32 {
  self.messages.length()
}

///|
/// Read-only snapshot of the message array. Returns a copy so callers cannot
/// mutate the reducer-owned transcript.
pub fn Transcript::messages_snapshot(self : Transcript) -> Array[Message] {
  self.messages.copy()
}
