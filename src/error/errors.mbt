///|
/// Structured quota/rate-limit verdict returned by a provider. Raised as
/// `ModelError::RateLimited` instead of `Transport` so hosts can schedule
/// recovery from typed data instead of parsing strings. Providers disagree on
/// the carrier (HTTP 429, Kimi's 403, gateway JSON fields, free text), so the
/// verdict deliberately carries no status code — only scheduling semantics.
///
/// `reset_at_ms` is the Unix epoch in milliseconds at which the provider
/// stated the quota window frees; `None` means no explicit reset time was
/// stated, so waiting is not schedulable and the caller should treat the
/// verdict as terminal for this turn. `provider_code` is the provider's own
/// machine code for the verdict when available (for example z.ai `"1308"`,
/// OpenAI `"usage_limit_reached"`). `message` is a bounded excerpt of the
/// provider message, safe to display.
#derive(Eq, Debug)
pub(all) struct RateLimitInfo {
  message : String
  reset_at_ms : Int64?
  provider_code : String?
}

///|
fn bounded_rate_limit_message(message : String) -> String {
  let chars : Array[Char] = []
  let mut truncated = false
  for char in message {
    if chars.length() >= 120 {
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
    label + "…"
  } else {
    label
  }
}

///|
/// Structured transient failure returned by a provider or transport adapter
/// (for example HTTP 408/502/503/504, upstream overload, or a connection drop).
/// Raised as `ModelError::Transient` so retry middleware can decide backoff
/// and retry eligibility from typed fields instead of parsing `Transport`
/// strings.
#derive(Eq, Debug)
pub(all) struct TransientErrorInfo {
  message : String
  status_code : Int32?
  retry_after_ms : Int64?
  stage : String
}

///|
pub fn TransientErrorInfo::TransientErrorInfo(
  message~ : String,
  status_code~ : Int32? = None,
  retry_after_ms~ : Int64? = None,
  stage~ : String = "transport",
) -> TransientErrorInfo {
  { message, status_code, retry_after_ms, stage, }
}

///|
#derive(Debug)
pub(all) suberror ModelError {
  RequestBuild(String)
  Transport(String)
  ResponseParse(String)
  /// The provider answered with a quota/rate-limit verdict instead of
  /// serving the request. Distinct from `Transport` throttles so a host can
  /// decide between waiting for `reset_at_ms` and failing fast.
  RateLimited(RateLimitInfo)
  /// A retryable transient failure carrying structured status/backoff metadata.
  Transient(TransientErrorInfo)
}

///|
pub impl Show for ModelError with fn to_string(self) -> String {
  match self {
    RequestBuild(msg) => "ModelError::RequestBuild(\{msg})"
    Transport(msg) => "ModelError::Transport(\{msg})"
    ResponseParse(msg) => "ModelError::ResponseParse(\{msg})"
    RateLimited(info) => {
      let code_label = match info.provider_code {
        Some(code) => code
        None => "none"
      }
      let reset_label = match info.reset_at_ms {
        Some(at) => "\{at}"
        None => "none"
      }
      "ModelError::RateLimited(code=\{code_label}, reset_at_ms=\{reset_label}, message=\{bounded_rate_limit_message(info.message)})"
    }
    Transient(info) => {
      let status_label = match info.status_code {
        Some(code) => "\{code}"
        None => "none"
      }
      let retry_label = match info.retry_after_ms {
        Some(ms) => "\{ms}"
        None => "none"
      }
      "ModelError::Transient(status=\{status_label}, retry_after_ms=\{retry_label}, stage=\{info.stage}, message=\{bounded_rate_limit_message(info.message)})"
    }
  }
}

///|
/// Errors raised by `DecisionPort::evaluate`. Provider adapters normalize
/// transport/protocol failures into this bounded provider-neutral surface.
#derive(Debug)
pub(all) suberror DecisionError {
  InvalidRequest(String)
  RequestBuild(String)
  Transport(String)
  ResponseParse(String)
  RateLimited(RateLimitInfo)
  TimedOut(timeout_ms~ : Int32)
}

///|
pub impl Show for DecisionError with fn to_string(self) -> String {
  match self {
    InvalidRequest(msg) => "DecisionError::InvalidRequest(\{msg})"
    RequestBuild(msg) => "DecisionError::RequestBuild(\{msg})"
    Transport(msg) => "DecisionError::Transport(\{msg})"
    ResponseParse(msg) => "DecisionError::ResponseParse(\{msg})"
    RateLimited(info) => {
      let code_label = match info.provider_code {
        Some(code) => code
        None => "none"
      }
      let reset_label = match info.reset_at_ms {
        Some(at) => "\{at}"
        None => "none"
      }
      "DecisionError::RateLimited(code=\{code_label}, reset_at_ms=\{reset_label}, message=\{bounded_rate_limit_message(info.message)})"
    }
    TimedOut(timeout_ms~) => "DecisionError::TimedOut(timeout_ms=\{timeout_ms})"
  }
}

///|
/// Errors raised by LogPort implementations. Logging failures stay explicit:
/// each consumer decides whether a failed write is best-effort or fatal.
#derive(Debug)
pub(all) suberror LogError {
  InvalidRecord(String)
  Write(String)
  Flush(String)
  Unavailable(String)
}

///|
pub impl Show for LogError with fn to_string(self) -> String {
  match self {
    InvalidRecord(msg) => "LogError::InvalidRecord(\{msg})"
    Write(msg) => "LogError::Write(\{msg})"
    Flush(msg) => "LogError::Flush(\{msg})"
    Unavailable(msg) => "LogError::Unavailable(\{msg})"
  }
}

///|
#derive(Debug)
pub(all) suberror SessionError {
  Load(String)
  Save(String)
  Conflict(String)
  Unsupported(String)
}

///|
pub extend SessionError with Show::{output}

///|
pub impl Show for SessionError with fn to_string(self : SessionError) -> String {
  match self {
    Load(msg) => "SessionError::Load(\{msg})"
    Save(msg) => "SessionError::Save(\{msg})"
    Conflict(msg) => "SessionError::Conflict(\{msg})"
    Unsupported(msg) => "SessionError::Unsupported(\{msg})"
  }
}

///|
#derive(Debug)
pub(all) suberror RuntimeError {
  UnknownTool(String)
  InvocationFailed(String)
  Transport(String)
  /// `ToolRegistry::register_strict` rejected a duplicate tool name.
  ToolAlreadyRegistered(String)
}

///|
pub extend RuntimeError with Show::{output}

///|
pub impl Show for RuntimeError with fn to_string(self) -> String {
  match self {
    UnknownTool(msg) => "RuntimeError::UnknownTool(\{msg})"
    InvocationFailed(msg) => "RuntimeError::InvocationFailed(\{msg})"
    Transport(msg) => "RuntimeError::Transport(\{msg})"
    ToolAlreadyRegistered(msg) => "RuntimeError::ToolAlreadyRegistered(\{msg})"
  }
}

///|
#derive(Debug)
pub(all) suberror AgentError {
  Model(String)
  Session(SessionError)
  Runtime(RuntimeError)
  /// The kernel tool-round budget rejected a batch. `consumed` is the round
  /// count at rejection (`limit + 1`); `limit` is the configured bound.
  ToolLoopExceeded(consumed~ : Int32, limit~ : Int32)
  /// The Agent already holds one admitted operation (turn, resume, compact,
  /// or wakeup). `operation_id` and `session` identify the incumbent so the
  /// loser can schedule around it; consumers must match on this variant and
  /// never on error text. A rejected admission mutates no session, identity,
  /// catalog, or lifecycle state.
  Busy(operation_id~ : String, session~ : String)
  PipelineAborted(String)
  Cancelled(String)
  AutoCompactFailed(String)
}

///|
pub extend AgentError with Show::{to_string}

///|
pub impl Show for AgentError with fn to_string(self : AgentError) -> String {
  match self {
    Model(msg) => "AgentError::Model(\{msg})"
    Session(err) => "AgentError::Session(\{err.to_string()})"
    Runtime(err) => "AgentError::Runtime(\{err.to_string()})"
    ToolLoopExceeded(consumed~, limit~) =>
      "AgentError::ToolLoopExceeded(consumed=\{consumed}, limit=\{limit}; raise AgentConfig.max_tool_rounds or set None for unbounded)"
    Busy(operation_id~, session~) =>
      "AgentError::Busy(operation_id=\{operation_id}, session=\{session})"
    PipelineAborted(msg) => "AgentError::PipelineAborted(\{msg})"
    Cancelled(msg) => "AgentError::Cancelled(\{msg})"
    AutoCompactFailed(msg) => "AgentError::AutoCompactFailed(\{msg})"
  }
}

///|
#derive(Debug)
pub(all) suberror MemoryError {
  Inbound(String)
  Store(String)
  Search(String)
  Delete(String)
}

///|
pub extend MemoryError with Show::{to_string}

///|
pub impl Show for MemoryError with fn to_string(self) -> String {
  match self {
    Inbound(msg) => "MemoryError::Inbound(\{msg})"
    Store(msg) => "MemoryError::Store(\{msg})"
    Search(msg) => "MemoryError::Search(\{msg})"
    Delete(msg) => "MemoryError::Delete(\{msg})"
  }
}

///|
/// Composition errors raised during Agent::new (manifest aggregation failures).
///
/// Every variant that involves a specific extension carries `manifest_id` so
/// callers can locate the offending extension without guessing. Multi-party
/// collisions carry the list of involved manifest ids.
#derive(Debug)
pub(all) suberror CompositionError {
  /// Two extensions declared a tool with the same name. Fail-fast; no
  /// last-wins routing. First arg is the tool name, second is a diagnostic
  /// message, third is the list of manifest ids that declared it.
  ToolCollision(String, String, manifests~ : Array[String])
  /// Two extensions declared a slash command with the same id.
  CommandCollision(String, manifests~ : Array[String])
  /// No extension contributed a ModelPort. Exactly one is required.
  MissingModel
  /// More than one extension contributed a ModelPort. Multi-model routing
  /// must be solved inside a meta-extension (e.g. posoco-ext-llm), not by
  /// declaring multiple top-level models.
  MultipleModels(manifests~ : Array[String])
  /// More than one extension contributed a DecisionPort. Routing among
  /// decision providers belongs inside one meta-extension.
  MultipleDecisions(manifests~ : Array[String])
  /// More than one extension contributed a LogPort. Fan-out belongs inside
  /// one logging meta-extension so durability/failure semantics stay explicit.
  MultipleLogs(manifests~ : Array[String])
  /// Empty extension list passed to Agent::new.
  EmptyManifests
  /// An extension manifest was malformed (e.g. empty id, structural issue).
  ManifestSchemaError(manifest_id~ : String, detail~ : String)
  /// An extension's `Lifecycle::on_compose` raised, failing the composition
  /// loudly. No partial Agent is produced. Extensions raise this themselves
  /// when a capability they need reads `None` in the `CompositionView`
  /// (typically because it was not declared in `requires`).
  ExtensionComposeFailed(manifest_id~ : String, detail~ : String)
  /// Event resources have one Agent owner for their entire lifetime.
  EventSystemAlreadyOwned
  /// A closed event resource cannot be used to construct an Agent.
  EventSystemClosed
}

///|
pub extend CompositionError with Show::{to_string}

///|
pub impl Show for CompositionError with fn to_string(self) -> String {
  match self {
    ToolCollision(name, msg, manifests~) =>
      "CompositionError::ToolCollision(\{name}: \{msg}; manifests=\{manifests.join(",")})"
    CommandCollision(name, manifests~) =>
      "CompositionError::CommandCollision(\{name}; manifests=\{manifests.join(",")})"
    MissingModel => "CompositionError::MissingModel"
    MultipleModels(manifests~) =>
      "CompositionError::MultipleModels(manifests=\{manifests.join(",")})"
    MultipleDecisions(manifests~) =>
      "CompositionError::MultipleDecisions(manifests=\{manifests.join(",")})"
    MultipleLogs(manifests~) =>
      "CompositionError::MultipleLogs(manifests=\{manifests.join(",")})"
    EmptyManifests => "CompositionError::EmptyManifests"
    EventSystemAlreadyOwned => "CompositionError::EventSystemAlreadyOwned"
    EventSystemClosed => "CompositionError::EventSystemClosed"
    ManifestSchemaError(manifest_id~, detail~) =>
      "CompositionError::ManifestSchemaError(manifest=\{manifest_id}, detail=\{detail})"
    ExtensionComposeFailed(manifest_id~, detail~) =>
      "CompositionError::ExtensionComposeFailed(manifest=\{manifest_id}, detail=\{detail})"
  }
}

///|
/// Errors raised by UiPort implementations. `UiPort::request` MUST raise one
/// of these typed variants instead of an untyped error, so that callers can
/// distinguish "user cancelled" from "this UI doesn't support requests".
#derive(Debug)
pub(all) suberror UiError {
  /// The UiPort does not support interactive requests at all (e.g. NoopUiPort,
  /// or a headless host). Distinct from Cancelled (which means the request
  /// was presented to the user and they dismissed it).
  Unsupported(detail~ : String)
  /// User saw the request and explicitly cancelled it.
  Cancelled
  /// The request payload was structurally invalid (e.g. Select with empty
  /// options). Raised by the UiPort before any user interaction.
  InvalidRequest(detail~ : String)
  /// The host reported a transport/IO failure while servicing the request.
  IoFailure(detail~ : String)
}

///|
pub impl Show for UiError with fn to_string(self) -> String {
  match self {
    Unsupported(detail~) => "UiError::Unsupported(\{detail})"
    Cancelled => "UiError::Cancelled"
    InvalidRequest(detail~) => "UiError::InvalidRequest(\{detail})"
    IoFailure(detail~) => "UiError::IoFailure(\{detail})"
  }
}

///|
/// Errors raised by CommandPort.invoke: unknown command id, invalid args,
/// or execution failure.
#derive(Debug)
pub(all) suberror CommandError {
  NotFound(String)
  InvalidArgs(reason~ : String)
  ExecutionFailed(String)
}

///|
pub impl Show for CommandError with fn to_string(self) -> String {
  match self {
    NotFound(id) => "CommandError::NotFound(\{id})"
    InvalidArgs(reason~) => "CommandError::InvalidArgs(\{reason})"
    ExecutionFailed(msg) => "CommandError::ExecutionFailed(\{msg})"
  }
}

///|
pub extend LogError with Show::{to_string}

///|
pub extend DecisionError with Show::{to_string}

///|
pub extend ModelError with Show::{to_string}

///|
pub extend UiError with Show::{to_string}

///|
pub extend CommandError with Show::{to_string}
