///|
const DEFAULT_READ_LIMIT : Int32 = 10

///|
const MAX_READ_LIMIT : Int32 = 50

///|
const MAX_SNIPPET_CHARS : Int32 = 600

///|
const MAX_TEXT_CHARS : Int32 = 1500

///|
const MAX_TOOL_ARG_CHARS : Int32 = 600

///|
const MAX_TOOL_RESULT_CHARS : Int32 = 1200

///|
fn truncate_chars(text : String, max_chars : Int32) -> String {
  let buf = StringBuilder()
  let mut count = 0
  let mut truncated = false
  for ch in text {
    if count >= max_chars {
      truncated = true
      break
    }
    buf.write_char(ch)
    count = count + 1
  }
  if truncated {
    buf.to_string() + " …[truncated]"
  } else {
    buf.to_string()
  }
}

///|
fn render_contents(contents : Array[@kernel.Content]) -> String {
  let parts : Array[String] = []
  for item in contents {
    match item {
      Text(text) =>
        if text != "" {
          parts.push(truncate_chars(text, MAX_TEXT_CHARS))
        }
      Image(media_type~, ..) => parts.push("[image:\{media_type}]")
    }
  }
  parts.join("\n")
}

///|
fn render_tool_outcome(outcome : @kernel.ToolOutcome) -> String {
  match outcome {
    Success(content~, ..) => truncate_chars(content, MAX_TOOL_RESULT_CHARS)
    SuccessWithAttachments(content~, attachments~, ..) => {
      let body = truncate_chars(content, MAX_TOOL_RESULT_CHARS)
      if attachments.is_empty() {
        body
      } else {
        "\{body} [+\{attachments.length()} attachment(s)]"
      }
    }
    ToolReportedError(content~, ..) =>
      "error: " + truncate_chars(content, MAX_TOOL_RESULT_CHARS)
    RuntimeFailure(error_category~, message~) =>
      "runtime_failure(\{error_category}): " +
      truncate_chars(message, MAX_TOOL_RESULT_CHARS)
    NotExecuted(reason~, ..) => "not_executed: \{reason.to_string()}"
  }
}

///|
fn render_message(index : Int32, message : @kernel.Message) -> String {
  match message {
    SystemMessage(content~) => {
      let body = render_contents(content)
      "[#\{index} system]\n\{body}"
    }
    UserMessage(content~) => {
      let body = render_contents(content)
      "[#\{index} user]\n\{body}"
    }
    AssistantMessage(content~, tool_calls~, ..) => {
      let lines : Array[String] = ["[#\{index} assistant]"]
      let body = render_contents(content)
      if body != "" {
        lines.push(body)
      }
      for call in tool_calls {
        let args_text = truncate_chars(
          call.arguments.stringify(),
          MAX_TOOL_ARG_CHARS,
        )
        lines.push("-> tool_call \{call.name.to_string()}(\{args_text})")
      }
      lines.join("\n")
    }
    ToolMessage(tool_name~, outcome~, ..) =>
      "[#\{index} tool:\{tool_name.to_string()}]\n\{render_tool_outcome(outcome)}"
  }
}

///|
fn slice_messages(
  messages : Array[@kernel.Message],
  from_index : Int32,
  limit : Int32,
) -> @port.SessionSlice {
  let total = messages.length()
  let start = if from_index < 0 {
    0
  } else if from_index > total {
    total
  } else {
    from_index
  }
  let clamped_limit = if limit < 0 { 0 } else { limit }
  let remaining = total - start
  let count = if clamped_limit > remaining { remaining } else { clamped_limit }
  let out : Array[@kernel.Message] = []
  for i in start..<(start + count) {
    out.push(messages[i])
  }
  { total_messages: total, from_index: start, messages: out, }
}

///|
fn arg_schema(ty : String, description : String) -> Json {
  Json::object(
    Map::from_array([
      ("type", Json::string(ty)),
      ("description", Json::string(description)),
    ]),
  )
}

///|
fn session_search_schema() -> Json {
  Json::object(
    Map::from_array([
      ("type", Json::string("object")),
      (
        "properties",
        Json::object(
          Map::from_array([
            (
              "query",
              arg_schema(
                "string", "Keywords or phrase to search across past sessions.",
              ),
            ),
            (
              "top_k",
              arg_schema(
                "integer", "Maximum hits to return; omit to use the store default.",
              ),
            ),
          ]),
        ),
      ),
      ("required", Json::array([Json::string("query")])),
    ]),
  )
}

///|
fn session_read_schema() -> Json {
  Json::object(
    Map::from_array([
      ("type", Json::string("object")),
      (
        "properties",
        Json::object(
          Map::from_array([
            (
              "session_id",
              arg_schema(
                "string", "Target past session ID from session_search.",
              ),
            ),
            (
              "from_index",
              arg_schema(
                "integer", "0-based starting message index (default 0).",
              ),
            ),
            (
              "limit",
              arg_schema(
                "integer", "Maximum number of messages to read (default 10, max 50).",
              ),
            ),
          ]),
        ),
      ),
      ("required", Json::array([Json::string("session_id")])),
    ]),
  )
}

///|
fn required_nonempty_string(
  args : Map[String, Json],
  tool : String,
  key : String,
) -> Result[String, String] {
  match args.get(key) {
    Some(String(s)) =>
      if s.trim() == "" {
        Err("\{tool}: argument '\{key}' must be non-empty")
      } else {
        Ok(s)
      }
    Some(_) => Err("\{tool}: argument '\{key}' must be a string")
    None => Err("\{tool}: missing required argument '\{key}'")
  }
}

///|
fn optional_int_arg(
  args : Map[String, Json],
  tool : String,
  key : String,
) -> Result[Int32?, String] {
  match args.get(key) {
    Some(Number(n, ..)) => {
      let v = n.to_int()
      if v.to_double() == n {
        Ok(Some(v))
      } else {
        Err("\{tool}: argument '\{key}' must be an integer")
      }
    }
    Some(_) => Err("\{tool}: argument '\{key}' must be an integer")
    None => Ok(None)
  }
}

///|
pub struct SessionToolProvider {
  store : &@port.SessionPort
  read_hydrated : (String) -> @types.Session?
  on_failure : (String) -> Unit
}

///|
pub fn SessionToolProvider::SessionToolProvider(
  store~ : &@port.SessionPort,
  read_hydrated~ : (String) -> @types.Session?,
  on_failure~ : (String) -> Unit,
) -> SessionToolProvider {
  { store, read_hydrated, on_failure, }
}

///|
pub impl @port.ToolProvider for SessionToolProvider with fn list_tools(
  _self : SessionToolProvider,
) -> Array[@kernel.ToolDef] {
  [
    ToolDef(
      name=@kernel.ToolName::unchecked("session_search"),
      description="Search past conversation sessions to confirm whether relevant prior work, bug fixes, or context exist. Returns matching session_id and 0-based message_index anchors for follow-up inspection with session_read.",
      input_schema=session_search_schema(),
      owner=@kernel.OwnerId::unchecked("placeholder"),
      policy=Sequential,
      provenance=Some("posoco.core"),
    ),
    ToolDef(
      name=@kernel.ToolName::unchecked("session_read"),
      description="Read a bounded window of messages around a message_index in a past session (located via session_search) to inspect and summarize the surrounding context.",
      input_schema=session_read_schema(),
      owner=@kernel.OwnerId::unchecked("placeholder"),
      policy=Sequential,
      provenance=Some("posoco.core"),
    ),
  ]
}

///|
async fn SessionToolProvider::execute_search(
  self : SessionToolProvider,
  ctx : @port.ToolCallContext,
  args : Map[String, Json],
) -> @kernel.ToolOutcome noraise {
  let query = match required_nonempty_string(args, "session_search", "query") {
    Ok(q) => q
    Err(msg) => return ToolReportedError(content=msg, structured=None)
  }
  let top_k = match optional_int_arg(args, "session_search", "top_k") {
    Ok(Some(v)) if v <= 0 =>
      return ToolReportedError(
        content="session_search: argument 'top_k' must be positive",
        structured=None,
      )
    Ok(v) => v
    Err(msg) => return ToolReportedError(content=msg, structured=None)
  }
  let exclude_session_id = ctx.scope.map(fn(s) { s.session_id.to_string() })
  let raw_hits : Result[Array[@port.SessionSearchHit], @error.SessionError] = Ok(
    self.store.search(query~, exclude_session_id?, top_k?),
  ) catch {
    err => Err(err)
  }
  let hits = match raw_hits {
    Ok(items) => items
    Err(err) => {
      let reason = err.to_string()
      (self.on_failure)("session_search: \{reason}")
      return ToolReportedError(
        content="session_search failed: \{reason}",
        structured=None,
      )
    }
  }
  let blocks : Array[String] = []
  let mut rank = 1
  for hit in hits {
    match exclude_session_id {
      Some(active) if hit.session_id == active => continue
      _ => ()
    }
    let snippet = truncate_chars(
      hit.snippet.trim().to_owned(),
      MAX_SNIPPET_CHARS,
    )
    blocks.push(
      "[\{rank}] session_id=\"\{hit.session_id}\" message_index=\{hit.message_index}\n\{snippet}",
    )
    rank = rank + 1
  }
  if blocks.is_empty() {
    Success(content="No matching sessions.", structured=None)
  } else {
    Success(content=blocks.join("\n\n"), structured=None)
  }
}

///|
async fn SessionToolProvider::execute_read(
  self : SessionToolProvider,
  ctx : @port.ToolCallContext,
  args : Map[String, Json],
) -> @kernel.ToolOutcome noraise {
  let session_id = match
    required_nonempty_string(args, "session_read", "session_id") {
    Ok(s) => s
    Err(msg) => return ToolReportedError(content=msg, structured=None)
  }
  match ctx.scope {
    Some(scope) if scope.session_id.to_string() == session_id =>
      return ToolReportedError(
        content="session_read: cannot read the active session '\{session_id}'; its transcript is already in context",
        structured=None,
      )
    _ => ()
  }
  let from_index = match optional_int_arg(args, "session_read", "from_index") {
    Ok(Some(v)) if v < 0 =>
      return ToolReportedError(
        content="session_read: argument 'from_index' must be non-negative",
        structured=None,
      )
    Ok(Some(v)) => v
    Ok(None) => 0
    Err(msg) => return ToolReportedError(content=msg, structured=None)
  }
  let limit = match optional_int_arg(args, "session_read", "limit") {
    Ok(Some(v)) if v <= 0 =>
      return ToolReportedError(
        content="session_read: argument 'limit' must be positive",
        structured=None,
      )
    Ok(Some(v)) => if v > MAX_READ_LIMIT { MAX_READ_LIMIT } else { v }
    Ok(None) => DEFAULT_READ_LIMIT
    Err(msg) => return ToolReportedError(content=msg, structured=None)
  }
  let slice : @port.SessionSlice = match (self.read_hydrated)(session_id) {
    Some(hydrated) => slice_messages(hydrated.messages, from_index, limit)
    None =>
      self.store.read_range(session_id, from_index, limit) catch {
        err => {
          let reason = err.to_string()
          (self.on_failure)("session_read: \{reason}")
          return ToolReportedError(
            content="session_read failed: \{reason}",
            structured=None,
          )
        }
      }
  }
  if slice.total_messages <= 0 {
    return ToolReportedError(
      content="session_read: session '\{session_id}' not found or empty",
      structured=None,
    )
  }
  if slice.messages.is_empty() {
    return Success(
      content="Session \"\{session_id}\" has \{slice.total_messages} message(s) (indices 0..=\{slice.total_messages - 1}); from_index \{from_index} is past the end.",
      structured=None,
    )
  }
  let end_index = slice.from_index + slice.messages.length()
  let rendered : Array[String] = [
    "Session \"\{session_id}\" (messages [\{slice.from_index}..\{end_index}) of \{slice.total_messages})",
  ]
  for i in 0..<slice.messages.length() {
    rendered.push(render_message(slice.from_index + i, slice.messages[i]))
  }
  Success(content=rendered.join("\n\n"), structured=None)
}

///|
pub impl @port.ToolProvider for SessionToolProvider with fn execute(
  self : SessionToolProvider,
  ctx : @port.ToolCallContext,
) -> @kernel.ToolOutcome raise @error.RuntimeError {
  let name = ctx.name.to_string()
  let args : Map[String, Json] = match ctx.arguments {
    Object(fields) => fields
    _ =>
      return ToolReportedError(
        content="\{name}: arguments must be a JSON object",
        structured=None,
      )
  }
  match name {
    "session_search" => self.execute_search(ctx, args)
    "session_read" => self.execute_read(ctx, args)
    _ => raise UnknownTool("No executor registered for tool '\{name}'")
  }
}

///|
pub extend SessionToolProvider with @port.ToolProvider::{execute, list_tools}
