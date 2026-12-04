///|
/// Provider-agnostic chat options: only the two fields every provider accepts. Provider-specific tuning (tool_choice, reasoning
/// effort, top_p, frequency_penalty, ...) belongs on the modelport's own
/// config struct, not on this shared bag — that way adding a new provider
/// never bloats the common type.
#derive(Eq, Debug)
pub(all) struct ChatOptions {
  temperature : Double?
  max_output_tokens : Int32?
}

///|
/// Streaming mode for `ModelPort::chat`. See trait doc.
///
/// `NoStream` lets the modelport skip chunk wire-format work entirely (no SSE
/// parsing, no callback construction). `Stream(cb)` asks it to emit each chunk
/// is a host/telemetry concern, not a transcript fact — but the chunk contract
/// is now the canonical `StreamChunk` type, not a private JSON shape.
#derive(Debug)
pub(all) enum StreamMode {
  NoStream
  Stream((StreamChunk) -> Unit)
}
