///|

///|
/// One append-safe session durability boundary. `from_index` is the number
/// of messages the caller believes are already persisted. `messages` is the
/// canonical tail to append. `metadata=None` means metadata is unchanged;
/// `Some(metadata)` replaces the session metadata at the same checkpoint.
///
/// Keeping message and metadata deltas in one operation prevents callers from
/// committing transcript progress while silently dropping session state such
/// as an automatic title, context state, or task bookkeeping.
#derive(Eq, Debug)
pub(all) struct SessionCheckpoint {
  from_index : Int32
  messages : Array[@kernel.Message]
  metadata : Map[String, Json]?
}

///|
pub extend SessionCheckpoint with Eq::{not_equal, equal}

///|
pub extend SessionCheckpoint with Debug::{to_repr}

///|
/// Prefix-branch payload for `SessionPort::fork`. `[0, at_index)` of `from_id`
/// becomes the initial transcript of the forked session carrying `metadata`.
#derive(Eq, Debug)
pub(all) struct SessionFork {
  from_id : String
  at_index : Int32
  messages : Array[@kernel.Message]
  metadata : Map[String, Json]
}

///|
pub extend SessionFork with Eq::{not_equal, equal}

///|
pub extend SessionFork with Debug::{to_repr}

///|
#derive(Eq, Debug)
pub(all) struct SessionItem {
  id : String
  metadata : Map[String, Json]
}

///|
pub extend SessionItem with Eq::{not_equal, equal}

///|
pub extend SessionItem with Debug::{to_repr}

///|
#derive(Eq, Debug)
pub(all) struct SessionSearchHit {
  session_id : String
  message_index : Int32
  snippet : String
}

///|
pub extend SessionSearchHit with Eq::{not_equal, equal}

///|
pub extend SessionSearchHit with Debug::{to_repr}

///|
#derive(Eq, Debug)
pub(all) struct SessionSlice {
  total_messages : Int32
  from_index : Int32
  messages : Array[@kernel.Message]
}

///|
pub extend SessionSlice with Eq::{not_equal, equal}

///|
pub extend SessionSlice with Debug::{to_repr}

///|
pub(open) trait SessionPort {
  async fn load(Self, id : String) -> @types.Session raise @error.SessionError
  async fn save(Self, id : String, session : @types.Session) -> Unit raise @error.SessionError
  /// Append a slice of messages to a session starting at `from_index`.
  /// Default implementation loads the session, concatenates the messages, and
  /// performs a full save, preserving existing third-party stores.
  async fn append_messages(
    Self,
    id : String,
    from_index : Int32,
    messages : ArrayView[@kernel.Message],
  ) -> Unit raise @error.SessionError = _
  /// Commit an append-only transcript tail together with an optional metadata
  /// replacement. Stores with an atomic/native checkpoint primitive should
  /// override this method. The default preserves compatibility: unchanged
  /// metadata delegates to `append_messages`; changed metadata performs a
  /// checked load + full save so the two pieces cannot diverge.
  async fn checkpoint(Self, id : String, checkpoint : SessionCheckpoint) -> Unit raise @error.SessionError = _
  /// Drop persisted messages at `from_index` and after, keeping
  /// `[0, from_index)`. `from_index` is clamped to the message bounds, so
  /// out-of-range values do not raise. Default implementation loads the
  /// session, slices the messages, and performs a full save (the same legal
  /// whole-session path compact uses), preserving metadata.
  async fn truncate(Self, id : String, from_index : Int32) -> Unit raise @error.SessionError = _
  /// Fork `[0, fork.at_index)` of `fork.from_id` into session `id` with
  /// `fork.metadata`. Stores supporting structural/copy-on-write branching can
  /// override this method; the default persists `fork.messages` via `save`.
  async fn fork(Self, id : String, fork : SessionFork) -> Unit raise @error.SessionError = _
  /// Permanently delete session `id`. Default raises `SessionError::Unsupported`
  /// so stores never silently pretend user data was deleted.
  async fn delete(Self, id : String) -> Unit raise @error.SessionError = _
  /// List persisted session headers. Ephemeral/write-only stores default to `[]`.
  async fn list(Self, limit? : Int32) -> Array[SessionItem] raise @error.SessionError = _
  /// Whether this store implements `search` (gates built-in `session_search`).
  fn supports_search(Self) -> Bool = _
  /// Search persisted sessions and return ranked coordinate anchors for `session_read`.
  async fn search(
    Self,
    query~ : String,
    exclude_session_id? : String,
    top_k? : Int32,
  ) -> Array[SessionSearchHit] raise @error.SessionError = _
  /// Read a contiguous slice `[from_index, from_index + limit)` of `id`.
  /// Default slices `load(id).messages`; indexed stores override to avoid full loads.
  async fn read_range(Self, id : String, from_index : Int32, limit : Int32) -> SessionSlice raise @error.SessionError = _
}

///|
impl SessionPort with fn truncate(self, id : String, from_index : Int32) -> Unit raise @error.SessionError {
  let session = self.load(id) catch {
    error =>
      raise Load(
        "session_id='\{id}', operation='truncate', category='SessionError::Load', cause='\{error.to_string()}'",
      )
  }
  let len = session.messages.length()
  let keep = if from_index < 0 {
    0
  } else if from_index > len {
    len
  } else {
    from_index
  }
  let kept : Array[@kernel.Message] = []
  for i in 0..<keep {
    kept.push(session.messages[i])
  }
  self.save(id, { messages: kept, metadata: session.metadata, }) catch {
    error =>
      raise Save(
        "session_id='\{id}', operation='truncate', category='SessionError::Save', cause='\{error.to_string()}'",
      )
  }
}

///|
impl SessionPort with fn append_messages(
  self,
  id : String,
  from_index : Int32,
  messages : ArrayView[@kernel.Message],
) -> Unit raise @error.SessionError {
  let _ = from_index
  let session = self.load(id)
  let merged = session.messages.copy()
  for msg in messages {
    merged.push(msg)
  }
  self.save(id, { messages: merged, metadata: session.metadata, })
}

///|
impl SessionPort with fn checkpoint(
  self,
  id : String,
  checkpoint : SessionCheckpoint,
) -> Unit raise @error.SessionError {
  match checkpoint.metadata {
    None => self.append_messages(id, checkpoint.from_index, checkpoint.messages)
    Some(metadata) => {
      let session = self.load(id)
      let merged = session.messages.copy()
      for msg in checkpoint.messages {
        merged.push(msg)
      }
      self.save(id, { messages: merged, metadata, })
    }
  }
}

///|
impl SessionPort with fn fork(self, id : String, fork : SessionFork) -> Unit raise @error.SessionError {
  self.save(id, { messages: fork.messages, metadata: fork.metadata, })
}

///|
impl SessionPort with fn delete(_self, id : String) -> Unit raise @error.SessionError {
  raise Unsupported(
    "SessionPort::delete is not implemented for session '\{id}'",
  )
}

///|
impl SessionPort with fn list(_self, limit? : Int32) -> Array[SessionItem] raise @error.SessionError {
  ignore(limit)
  []
}

///|
impl SessionPort with fn supports_search(_self) -> Bool {
  false
}

///|
impl SessionPort with fn search(
  _self,
  query~ : String,
  exclude_session_id? : String,
  top_k? : Int32,
) -> Array[SessionSearchHit] raise @error.SessionError {
  ignore(query)
  ignore(exclude_session_id)
  ignore(top_k)
  raise Unsupported("SessionPort::search is not implemented")
}

///|
impl SessionPort with fn read_range(
  self,
  id : String,
  from_index : Int32,
  limit : Int32,
) -> SessionSlice raise @error.SessionError {
  let session = self.load(id)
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
    messages.push(session.messages[i])
  }
  { total_messages: total, from_index: start, messages, }
}
