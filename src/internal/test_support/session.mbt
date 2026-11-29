///|
/// A recorded session operation. Constructors are prefixed with `Op` to avoid
/// ambiguity with `SessionError::Load`/`SessionError::Save`.
#derive(Debug)
pub(all) enum SessionOp {
  OpLoad(id~ : String, result~ : Result[@types.Session, @error.SessionError])
  OpSave(
    id~ : String,
    metadata~ : Map[String, Json],
    result~ : Result[Unit, @error.SessionError],
  )
  OpAppend(
    id~ : String,
    from_index~ : Int32,
    messages~ : Array[@kernel.Message],
    result~ : Result[Unit, @error.SessionError],
  )
  OpCheckpoint(
    id~ : String,
    checkpoint~ : @port.SessionCheckpoint,
    result~ : Result[Unit, @error.SessionError],
  )
  OpTruncate(
    id~ : String,
    from_index~ : Int32,
    result~ : Result[Unit, @error.SessionError],
  )
  OpFork(
    id~ : String,
    fork~ : @port.SessionFork,
    result~ : Result[Unit, @error.SessionError],
  )
  OpDelete(id~ : String, result~ : Result[Unit, @error.SessionError])
}

///|
pub extend SessionOp with Debug::{to_repr}

///|
/// SessionPort fake that keeps an in-memory map and records every load/save
/// with the metadata snapshot at save time. Load/save failures are
/// configurable per id.
pub(all) struct RecordingSessionPort {
  store : Map[String, @types.Session]
  mut load_failures : Map[String, @error.SessionError]
  mut save_failures : Array[String]
  mut ops : Array[SessionOp]
  mut search_enabled : Bool
}

///|
pub fn RecordingSessionPort::RecordingSessionPort() -> RecordingSessionPort {
  {
    store: Map::from_array([]),
    load_failures: Map::from_array([]),
    save_failures: [],
    ops: [],
    search_enabled: false,
  }
}

///|
pub fn RecordingSessionPort::enable_search(self : RecordingSessionPort) -> Unit {
  self.search_enabled = true
}

///|
/// Seed a session id with an existing session (including metadata).
pub fn RecordingSessionPort::seed(
  self : RecordingSessionPort,
  id : String,
  session : @types.Session,
) -> Unit {
  self.store[id] = snapshot_session(session.messages, session.metadata)
}

///|
/// Configure load to fail for a given id.
pub fn RecordingSessionPort::fail_load(
  self : RecordingSessionPort,
  id : String,
  err : @error.SessionError,
) -> Unit {
  self.load_failures[id] = err
}

///|
/// Configure save to fail for a given id (all subsequent saves to that id).
pub fn RecordingSessionPort::fail_save(
  self : RecordingSessionPort,
  id : String,
) -> Unit {
  self.save_failures.push(id)
}

///|
pub fn RecordingSessionPort::heal_save(
  self : RecordingSessionPort,
  id : String,
) -> Unit {
  let kept : Array[String] = []
  for entry in self.save_failures {
    if entry != id {
      kept.push(entry)
    }
  }
  self.save_failures.clear()
  for entry in kept {
    self.save_failures.push(entry)
  }
}

///|
/// Recorded operations in order.
pub fn RecordingSessionPort::ops(
  self : RecordingSessionPort,
) -> Array[SessionOp] {
  self.ops.map(fn(op) {
    match op {
      OpLoad(id~, result~) =>
        OpLoad(
          id~,
          result=match result {
            Ok(session) =>
              Ok(snapshot_session(session.messages, session.metadata))
            Err(error) => Err(error)
          },
        )
      OpSave(id~, metadata~, result~) =>
        OpSave(
          id~,
          metadata=@message_snapshot.snapshot_metadata(metadata),
          result~,
        )
      OpAppend(id~, from_index~, messages~, result~) =>
        OpAppend(
          id~,
          from_index~,
          messages=@message_snapshot.snapshot_messages(messages),
          result~,
        )
      OpCheckpoint(id~, checkpoint~, result~) =>
        OpCheckpoint(
          id~,
          checkpoint={
            from_index: checkpoint.from_index,
            messages: @message_snapshot.snapshot_messages(checkpoint.messages),
            metadata: match checkpoint.metadata {
              Some(value) => Some(@message_snapshot.snapshot_metadata(value))
              None => None
            },
          },
          result~,
        )
      OpTruncate(id~, from_index~, result~) =>
        OpTruncate(id~, from_index~, result~)
      OpFork(id~, fork~, result~) =>
        OpFork(
          id~,
          fork={
            from_id: fork.from_id,
            at_index: fork.at_index,
            messages: @message_snapshot.snapshot_messages(fork.messages),
            metadata: @message_snapshot.snapshot_metadata(fork.metadata),
          },
          result~,
        )
      OpDelete(id~, result~) => OpDelete(id~, result~)
    }
  })
}

///|
/// All save operations, in order, as (id, metadata_snapshot) pairs.
pub fn RecordingSessionPort::save_snapshots(
  self : RecordingSessionPort,
) -> Array[(String, Map[String, Json])] {
  let out : Array[(String, Map[String, Json])] = []
  for op in self.ops {
    match op {
      OpSave(id~, metadata~, ..) =>
        out.push((id, @message_snapshot.snapshot_metadata(metadata)))
      _ => ()
    }
  }
  out
}

///|
fn RecordingSessionPort::guard_save(
  self : RecordingSessionPort,
  id : String,
) -> @error.SessionError? {
  if self.save_failures.contains(id) {
    Some(Save("configured save failure for '\{id}'"))
  } else {
    None
  }
}

///|
fn[T] RecordingSessionPort::record(
  self : RecordingSessionPort,
  op : SessionOp,
  result : Result[T, @error.SessionError],
) -> T raise @error.SessionError {
  self.ops.push(op)
  match result {
    Ok(value) => value
    Err(e) => raise e
  }
}

///|
pub extend RecordingSessionPort with @port.SessionPort::{
  load,
  save,
  append_messages,
  checkpoint,
  truncate,
  fork,
  delete,
  list,
  supports_search,
  search,
  read_range,
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn load(
  self,
  id : String,
) -> @types.Session raise @error.SessionError {
  let result : Result[@types.Session, @error.SessionError] = match
    self.load_failures.get(id) {
    Some(e) => Err(e)
    None =>
      match self.store.get(id) {
        Some(s) => Ok(snapshot_session(s.messages, s.metadata))
        None => Ok({ messages: [], metadata: Map::from_array([]), })
      }
  }
  let recorded_result = match result {
    Ok(session) => Ok(snapshot_session(session.messages, session.metadata))
    Err(error) => Err(error)
  }
  self.record(OpLoad(id~, result=recorded_result), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn save(
  self,
  id : String,
  session : @types.Session,
) -> Unit raise @error.SessionError {
  let meta_copy = @message_snapshot.snapshot_metadata(session.metadata)
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      self.store[id] = snapshot_session(session.messages, session.metadata)
      Ok(())
    }
  }
  self.record(OpSave(id~, metadata=meta_copy, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn append_messages(
  self,
  id : String,
  from_index : Int32,
  messages : ArrayView[@kernel.Message],
) -> Unit raise @error.SessionError {
  let msg_copy = @message_snapshot.snapshot_messages(messages.to_owned())
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      let session = match self.store.get(id) {
        Some(s) => snapshot_session(s.messages, s.metadata)
        None => { messages: [], metadata: Map::from_array([]), }
      }
      let merged = session.messages.copy()
      for msg in msg_copy {
        merged.push(msg)
      }
      self.store[id] = { messages: merged, metadata: session.metadata, }
      Ok(())
    }
  }
  self.record(OpAppend(id~, from_index~, messages=msg_copy, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn truncate(
  self,
  id : String,
  from_index : Int32,
) -> Unit raise @error.SessionError {
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      let session = match self.store.get(id) {
        Some(s) => snapshot_session(s.messages, s.metadata)
        None => { messages: [], metadata: Map::from_array([]), }
      }
      let len = session.messages.length()
      let keep = if from_index < 0 {
        0
      } else if from_index > len {
        len
      } else {
        from_index
      }
      let kept = session.messages[:keep].to_owned()
      self.store[id] = { messages: kept, metadata: session.metadata, }
      Ok(())
    }
  }
  self.record(OpTruncate(id~, from_index~, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn fork(
  self,
  id : String,
  fork : @port.SessionFork,
) -> Unit raise @error.SessionError {
  let fork_copy : @port.SessionFork = {
    from_id: fork.from_id,
    at_index: fork.at_index,
    messages: @message_snapshot.snapshot_messages(fork.messages),
    metadata: @message_snapshot.snapshot_metadata(fork.metadata),
  }
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      let messages = match self.store.get(fork.from_id) {
        Some(parent) if fork.at_index >= 0 &&
          fork.at_index <= parent.messages.length() =>
          @message_snapshot.snapshot_messages(
            parent.messages[:fork.at_index].to_owned(),
          )
        _ => @message_snapshot.snapshot_messages(fork.messages)
      }
      self.store[id] = {
        messages,
        metadata: @message_snapshot.snapshot_metadata(fork.metadata),
      }
      Ok(())
    }
  }
  self.record(OpFork(id~, fork=fork_copy, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn checkpoint(
  self,
  id : String,
  checkpoint : @port.SessionCheckpoint,
) -> Unit raise @error.SessionError {
  let checkpoint_copy : @port.SessionCheckpoint = {
    from_index: checkpoint.from_index,
    messages: @message_snapshot.snapshot_messages(checkpoint.messages),
    metadata: match checkpoint.metadata {
      Some(value) => Some(@message_snapshot.snapshot_metadata(value))
      None => None
    },
  }
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      let session = match self.store.get(id) {
        Some(value) => snapshot_session(value.messages, value.metadata)
        None => { messages: [], metadata: Map::from_array([]), }
      }
      let merged = session.messages.copy()
      for message in checkpoint.messages {
        merged.push(@message_snapshot.snapshot_message(message))
      }
      let metadata = match checkpoint.metadata {
        Some(value) => @message_snapshot.snapshot_metadata(value)
        None => session.metadata
      }
      self.store[id] = { messages: merged, metadata, }
      Ok(())
    }
  }
  self.record(OpCheckpoint(id~, checkpoint=checkpoint_copy, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn delete(
  self,
  id : String,
) -> Unit raise @error.SessionError {
  let result : Result[Unit, @error.SessionError] = match self.guard_save(id) {
    Some(e) => Err(e)
    None => {
      self.store.remove(id)
      Ok(())
    }
  }
  self.record(OpDelete(id~, result~), result)
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn list(
  self,
  limit? : Int32,
) -> Array[@port.SessionItem] raise @error.SessionError {
  match self.load_failures.get("*list*") {
    Some(e) => raise e
    None => ()
  }
  let ids = self.store.keys().to_array()
  ids.sort()
  let max_items = match limit {
    Some(n) => if n < 0 { 0 } else { n }
    None => ids.length()
  }
  let out : Array[@port.SessionItem] = []
  for id in ids {
    if out.length() >= max_items {
      break
    }
    match self.store.get(id) {
      Some(session) =>
        out.push({
          id,
          metadata: @message_snapshot.snapshot_metadata(session.metadata),
        })
      None => ()
    }
  }
  out
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn supports_search(
  self,
) -> Bool {
  self.search_enabled
}

///|
fn message_search_haystack(message : @kernel.Message) -> String {
  let parts : Array[String] = []
  match message {
    SystemMessage(content~) | UserMessage(content~) =>
      for item in content {
        match item {
          Text(t) => parts.push(t)
          Image(..) => ()
        }
      }
    AssistantMessage(content~, ..) =>
      for item in content {
        match item {
          Text(t) => parts.push(t)
          Image(..) => ()
        }
      }
    ToolMessage(outcome~, ..) =>
      match outcome {
        Success(content~, ..)
        | SuccessWithAttachments(content~, ..)
        | ToolReportedError(content~, ..) => parts.push(content)
        RuntimeFailure(message~, ..) => parts.push(message)
        NotExecuted(..) => ()
      }
  }
  parts.join("\n")
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn search(
  self,
  query~ : String,
  exclude_session_id? : String,
  top_k? : Int32,
) -> Array[@port.SessionSearchHit] raise @error.SessionError {
  if !self.search_enabled {
    raise Unsupported("search is not enabled on RecordingSessionPort")
  }
  match self.load_failures.get("*search*") {
    Some(e) => raise e
    None => ()
  }
  let needle = query.to_lower()
  let max_hits = match top_k {
    Some(n) => if n < 0 { 0 } else { n }
    None => 20
  }
  let ids = self.store.keys().to_array()
  ids.sort()
  let hits : Array[@port.SessionSearchHit] = []
  for sid in ids {
    match exclude_session_id {
      Some(excluded) if sid == excluded => continue
      _ => ()
    }
    match self.store.get(sid) {
      Some(session) =>
        for i in 0..<session.messages.length() {
          if hits.length() >= max_hits {
            return hits
          }
          let hay = message_search_haystack(session.messages[i])
          if hay.to_lower().contains(needle) {
            hits.push({ session_id: sid, message_index: i, snippet: hay, })
          }
        }
      None => ()
    }
  }
  hits
}

///|
pub impl @port.SessionPort for RecordingSessionPort with fn read_range(
  self,
  id : String,
  from_index : Int32,
  limit : Int32,
) -> @port.SessionSlice raise @error.SessionError {
  match self.load_failures.get(id) {
    Some(e) => raise e
    None => ()
  }
  let session = match self.store.get(id) {
    Some(s) => s
    None => return { total_messages: 0, from_index: 0, messages: [], }
  }
  let total = session.messages.length()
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
  let messages : Array[@kernel.Message] = []
  for i in start..<(start + count) {
    messages.push(@message_snapshot.snapshot_message(session.messages[i]))
  }
  { total_messages: total, from_index: start, messages, }
}
