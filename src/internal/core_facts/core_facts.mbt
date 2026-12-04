///|
priv struct CoreSourceCapture {
  session_id : String
  /// Deep snapshot of the exact source the model consumer receives.
  messages : Array[@kernel.Message]
  metadata : Map[String, Json]
  /// Fork's trimmed prefix; full length for NewThread compact.
  prefix : Int32
}

///|
priv struct CoreCommit {
  run_id : String
  revision : Int32
  savepoint_id : String
  raw_messages : Array[@kernel.Message]
}

///|
/// Private read failure surface. `UnknownSession` is the only case that may
/// initialize from an external seed; `Unreadable` is a known fact capture
/// failure and must never fall back to a store or old current.
pub suberror CoreReadError {
  UnknownSession(sid~ : String)
  Unreadable(sid~ : String, reason~ : String)
}

///|
priv enum CoreFactsState {
  /// The current operation may accept committed boundaries and capture a
  /// source. It is not a completion claim.
  Tracking(run_id~ : String)
  /// A full terminal transcript or child provenance is recorded.
  Complete
  /// Untracked/incomplete. Never used as a source or terminal replacement.
  Stopped(run_id~ : String, reason~ : String)
  /// A child sid is known but its source edge could not be recorded; later
  /// loads must not silently hydrate it as an unknown root.
  MissingProvenance
}

///|
pub struct CoreFacts {
  priv store : CoreVersionStore
  priv state : Map[String, CoreFactsState]
  /// Metadata captured at admission; committed boundaries do not change it.
  priv metadata : Map[String, Map[String, Json]]
  /// Last committed boundary per session, for duplicate suppression and
  /// terminal metadata updates.
  priv last_commit : Map[String, CoreCommit]
  /// Frozen safe-point source keyed by run id.
  priv pending_source : Map[String, CoreSourceCapture]
  /// Synchronous-boundary failures waiting for the Agent diagnostic path.
  priv pending_errors : Array[String]
  /// Facts whose latest capture failed or whose content is known inconsistent.
  /// This is independent of the operation state: `Stopped`/`Complete` do not
  /// by themselves make a confirmed current unreadable.
  priv unreadable : Map[String, String]
}

///|
pub fn CoreFacts::CoreFacts() -> CoreFacts {
  {
    store: CoreVersionStore(),
    state: Map::from_array([]),
    metadata: Map::from_array([]),
    last_commit: Map::from_array([]),
    pending_source: Map::from_array([]),
    pending_errors: [],
    unreadable: Map::from_array([]),
  }
}

///|
/// Record the first loaded view of a session as version 0. An existing sid is
/// never overwritten. A known child with lost provenance is refused instead of
/// being silently re-rooted.
pub fn CoreFacts::hydrate(
  self : CoreFacts,
  session_id : String,
  messages : Array[@kernel.Message],
  metadata : Map[String, Json],
) -> Result[Unit, String] {
  if self.store.sessions.contains(session_id) {
    return Ok(())
  }
  // A runtime-known capture failure is never washed by rereading a store.
  if self.state.get(session_id) is Some(MissingProvenance) {
    return Err("known child missing provenance; refusing root hydration")
  }
  // A fresh runtime may legally recover a child that only carries lineage
  // metadata. The parent version is intentionally not required or fabricated.
  let recorded : Result[Int32, CoreVersionError] = Ok(
    self.store.record_full(session_id, messages, metadata),
  ) catch {
    error => Err(error)
  }
  match recorded {
    Ok(_) => Ok(())
    Err(error) => Err("hydrate failed: " + core_shadow_error_label(error))
  }
}

///|
/// Arm shadow tracking after admission has decided the operation baseline and
/// confirmed the core still matches the loaded view. No core fact is written
/// here: facts are recorded only from a journal-committed boundary.
pub fn CoreFacts::admit(
  self : CoreFacts,
  session_id : String,
  _baseline : Array[@kernel.Message],
  metadata : Map[String, Json],
  loaded : Array[@kernel.Message],
  run_id : String,
) -> Result[Unit, String] {
  if self.unreadable.get(session_id) is Some(_) {
    return Err("known fact capture failure; shadow tracking disabled")
  }
  if !self.store.sessions.contains(session_id) &&
    self.state.get(session_id) is Some(MissingProvenance) {
    return Err("known child missing provenance; shadow tracking disabled")
  }
  self.state[session_id] = Stopped(run_id~, reason="admission_pending")
  self.last_commit.remove(session_id)
  self.pending_source.remove(run_id)
  let current : Result[CoreCurrent, CoreVersionError] = Ok(
    self.store.current(session_id),
  ) catch {
    error => Err(error)
  }
  match current {
    Err(UnknownSession(..)) => {
      self.accept(session_id, metadata, run_id)
      Ok(())
    }
    Err(error) => {
      self.state[session_id] = Stopped(
        run_id~,
        reason="admission_current_failed",
      )
      self.unreadable[session_id] = "admission_current_failed"
      Err("admission current failed: " + core_shadow_error_label(error))
    }
    Ok(current) =>
      if !core_shadow_messages_equal(current.session.messages, loaded) {
        self.state[session_id] = Stopped(run_id~, reason="admission_conflict")
        self.unreadable[session_id] = "admission_conflict"
        Err(
          "core current does not match the loaded session; shadow tracking stopped for this operation",
        )
      } else {
        self.accept(session_id, metadata, run_id)
        Ok(())
      }
  }
}

///|
fn CoreFacts::accept(
  self : CoreFacts,
  session_id : String,
  metadata : Map[String, Json],
  run_id : String,
) -> Unit {
  self.metadata[session_id] = @message_snapshot.snapshot_metadata(metadata)
  self.state[session_id] = Tracking(run_id~)
}

///|
pub fn CoreFacts::stop(
  self : CoreFacts,
  session_id : String,
  run_id : String,
  reason : String,
) -> Unit {
  match self.state.get(session_id) {
    Some(Tracking(run_id=state_run)) if state_run == run_id =>
      self.state[session_id] = Stopped(run_id~, reason~)
    Some(Stopped(run_id=state_run, reason=state_reason)) if state_run == run_id =>
      self.state[session_id] = Stopped(run_id~, reason=state_reason)
    None => self.state[session_id] = Stopped(run_id~, reason~)
    _ => ()
  }
  self.pending_source.remove(run_id)
}

///|
/// Demote an unfinished run to `Stopped`; `Complete` and `MissingProvenance`
/// survive, and a different run's state is left alone.
pub fn CoreFacts::finish_run(
  self : CoreFacts,
  session_id : String,
  run_id : String,
  reason : String,
) -> Unit {
  match self.state.get(session_id) {
    Some(Tracking(run_id=state_run)) if state_run == run_id =>
      self.state[session_id] = Stopped(run_id~, reason~)
    _ => ()
  }
  self.pending_source.remove(run_id)
}

///|
fn CoreFacts::mark_complete(self : CoreFacts, session_id : String) -> Unit {
  self.state[session_id] = Complete
}

///|
/// Remember that a child sid's source edge could not be recorded. Only a child
/// with no core body is marked: an existing core body already has its own
/// provenance.
pub fn CoreFacts::mark_missing_provenance(
  self : CoreFacts,
  session_id : String,
) -> Unit {
  if !self.store.sessions.contains(session_id) {
    self.state[session_id] = MissingProvenance
  }
}

///|
/// State-independent read of the trusted core snapshot. An operation ending as
/// Stopped due to normal diversion/cancel does not make its last confirmed
/// current unreadable; a known capture failure does.
pub fn CoreFacts::read_session(
  self : CoreFacts,
  session_id : String,
) -> @types.Session raise CoreReadError {
  match self.unreadable.get(session_id) {
    Some(reason) => raise Unreadable(sid=session_id, reason~)
    None => ()
  }
  if self.state.get(session_id) is Some(MissingProvenance) {
    raise Unreadable(sid=session_id, reason="missing_provenance")
  }
  let current : Result[CoreCurrent, CoreVersionError] = Ok(
    self.store.current(session_id),
  ) catch {
    error => Err(error)
  }
  match current {
    Ok(value) => value.session
    Err(UnknownSession(..)) => raise UnknownSession(sid=session_id)
    Err(error) =>
      raise Unreadable(sid=session_id, reason=core_shadow_error_label(error))
  }
}

///|
/// Read the pinned creation source of the current version as a deep snapshot.
/// The source's internal version/key representation never leaves this package.
pub fn CoreFacts::read_source(
  self : CoreFacts,
  session_id : String,
) -> @types.Session? {
  let lineage = match self.store.sessions.get(session_id) {
    Some(value) => value
    None => return None
  }
  let current = lineage.versions[lineage.versions.length() - 1]
  let source = match current.source {
    Some(value) => value
    None => return None
  }
  let resolved : Result[@types.Session, CoreVersionError] = Ok(
    self.store.resolve_source(source),
  ) catch {
    error => Err(error)
  }
  match resolved {
    Ok(value) => Some(value)
    Err(_) => None
  }
}

///|
pub fn CoreFacts::has_session(self : CoreFacts, session_id : String) -> Bool {
  self.store.sessions.contains(session_id)
}

///|
pub fn CoreFacts::evict_session(self : CoreFacts, session_id : String) -> Unit {
  self.store.detach_dependents_and_remove(session_id)
  self.state.remove(session_id)
  self.metadata.remove(session_id)
  self.last_commit.remove(session_id)
  self.unreadable.remove(session_id)
  let stale_runs : Array[String] = []
  for run_id, capture in self.pending_source {
    if capture.session_id == session_id {
      stale_runs.push(run_id)
    }
  }
  for run_id in stale_runs {
    self.pending_source.remove(run_id)
  }
}

///|
fn CoreFacts::is_tracked(self : CoreFacts, session_id : String) -> Bool {
  match self.state.get(session_id) {
    Some(Tracking(..)) => true
    _ => false
  }
}

///|
pub fn CoreFacts::take_errors(self : CoreFacts) -> Array[String] {
  let errors = self.pending_errors.copy()
  self.pending_errors.clear()
  errors
}

///|
/// Freeze the exact source the model consumer receives. No permanent source
/// snapshot is allocated here: Replace, model failure, cancellation, and
/// unrelated paths must leave no orphan snapshot.
pub fn CoreFacts::capture_source(
  self : CoreFacts,
  run_id : String,
  session_id : String,
  messages : Array[@kernel.Message],
  prefix : Int32,
) -> Unit {
  self.pending_source.remove(run_id)
  if !self.is_tracked(session_id) {
    return
  }
  match self.state.get(session_id) {
    Some(Tracking(run_id=state_run)) if state_run == run_id => ()
    _ => return
  }
  let metadata = match self.metadata.get(session_id) {
    Some(value) => value
    None => {
      self.state[session_id] = Stopped(
        run_id~,
        reason="source_missing_admission_metadata",
      )
      self.pending_errors.push(
        "source capture failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", missing admission metadata",
      )
      return
    }
  }
  self.pending_source[run_id] = {
    session_id,
    messages: @message_snapshot.snapshot_messages(messages),
    metadata: @message_snapshot.snapshot_metadata(metadata),
    prefix,
  }
}

///|
/// Create the child core version from the frozen safe-point capture.
pub fn CoreFacts::record_new_thread(
  self : CoreFacts,
  run_id : String,
  parent_session_id : String,
  child_session_id : String,
  child_messages : Array[@kernel.Message],
  child_metadata : Map[String, Json],
) -> Result[Unit, String] {
  let capture = match self.pending_source.get(run_id) {
    Some(value) => value
    None => return Err("no frozen source capture for this run")
  }
  self.pending_source.remove(run_id)
  if capture.session_id != parent_session_id {
    return Err("frozen source session does not match the parent")
  }
  match self.state.get(parent_session_id) {
    Some(Tracking(run_id=state_run)) if state_run == run_id => ()
    _ => return Err("parent shadow tracking is not active for this run")
  }
  let mut allocated_snapshot : Int32? = None
  let alloc_source = fn() -> CoreSource {
    let version = self.store.record_source_snapshot(
      parent_session_id,
      capture.messages,
      capture.metadata,
    )
    allocated_snapshot = Some(version)
    { sid: parent_session_id, version, prefix: capture.prefix, }
  }
  let source_result : Result[CoreSource, CoreVersionError] = Ok(
    match self.store.current(parent_session_id) {
      current if core_shadow_messages_equal(
          current.session.messages,
          capture.messages,
        ) =>
        {
          sid: parent_session_id,
          version: current.version,
          prefix: capture.prefix,
        }
      _ => alloc_source()
    },
  ) catch {
    UnknownSession(..) => Ok(alloc_source())
    error => Err(error)
  }
  let source = match source_result {
    Ok(value) => value
    Err(error) => {
      self.state[parent_session_id] = Stopped(
        run_id~,
        reason="child_source_snapshot_failed",
      )
      return Err(
        "child source snapshot failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", parent=" +
        @diagnostic.safe_error_label(parent_session_id) +
        ", " +
        core_shadow_error_label(error),
      )
    }
  }
  let validated : Result[@types.Session, CoreVersionError] = Ok(
    self.store.resolve_source(source),
  ) catch {
    error => Err(error)
  }
  match validated {
    Ok(_) => ()
    Err(error) => {
      self.revoke_source_snapshot(parent_session_id, allocated_snapshot)
      return Err(
        "frozen source invalid: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", parent=" +
        @diagnostic.safe_error_label(parent_session_id) +
        ", " +
        core_shadow_error_label(error),
      )
    }
  }
  let recorded : Result[Int32, CoreVersionError] = Ok(
    self.store.record_derived_content(
      child_session_id, source, child_messages, child_metadata,
    ),
  ) catch {
    error => Err(error)
  }
  match recorded {
    Ok(_) => {
      self.mark_complete(child_session_id)
      Ok(())
    }
    Err(error) => {
      self.revoke_source_snapshot(parent_session_id, allocated_snapshot)
      Err("child provenance record failed: " + core_shadow_error_label(error))
    }
  }
}

///|
fn CoreFacts::revoke_source_snapshot(
  self : CoreFacts,
  session_id : String,
  version : Int32?,
) -> Unit {
  match version {
    Some(value) => self.store.remove_source_snapshot(session_id, value)
    None => ()
  }
}

///|
/// Record one journal-committed boundary from the full RunState transcript.
/// Called synchronously after the journal barrier and before dispatch.
pub fn CoreFacts::record_boundary(
  self : CoreFacts,
  run_id : String,
  session_id : String,
  committed_revision : Int32,
  savepoint_id : String,
  is_terminal : Bool,
  messages : Array[@kernel.Message],
  metadata_update~ : Map[String, Json]? = None,
) -> Unit {
  match self.state.get(session_id) {
    Some(Tracking(run_id=state_run)) if state_run == run_id => ()
    _ => return
  }
  match self.last_commit.get(session_id) {
    Some(commit) if commit.run_id == run_id &&
      commit.revision == committed_revision &&
      commit.savepoint_id == savepoint_id => return
    _ => ()
  }
  let metadata = match self.metadata.get(session_id) {
    Some(value) => value
    None => {
      self.state[session_id] = Stopped(
        run_id~,
        reason="missing_admission_metadata",
      )
      self.unreadable[session_id] = "missing_admission_metadata"
      self.pending_errors.push(
        "boundary record failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", missing admission metadata",
      )
      return
    }
  }
  let metadata = metadata_update.unwrap_or(metadata)
  if !self.store.sessions.contains(session_id) {
    let recorded : Result[Int32, CoreVersionError] = Ok(
      self.store.record_full(session_id, messages, metadata),
    ) catch {
      error => Err(error)
    }
    match recorded {
      Ok(_) => {
        if metadata_update is Some(_) {
          self.metadata[session_id] = @message_snapshot.snapshot_metadata(
            metadata,
          )
        }
        self.last_commit[session_id] = {
          run_id,
          revision: committed_revision,
          savepoint_id,
          raw_messages: messages,
        }
        if is_terminal {
          self.state[session_id] = Complete
        }
      }
      Err(error) => {
        self.state[session_id] = Stopped(
          run_id~,
          reason="boundary_record_failed",
        )
        self.unreadable[session_id] = "boundary_record_failed"
        self.pending_errors.push(
          "boundary record failed: run=" +
          @diagnostic.safe_error_label(run_id) +
          ", session=" +
          @diagnostic.safe_error_label(session_id) +
          ", " +
          core_shadow_error_label(error),
        )
      }
    }
    return
  }
  let current_messages : Result[Array[@kernel.Message], CoreVersionError] = Ok(
    self.store.head_messages_readonly(session_id),
  ) catch {
    error => Err(error)
  }
  let current_messages = match current_messages {
    Ok(value) => value
    Err(error) => {
      self.state[session_id] = Stopped(
        run_id~,
        reason="boundary_current_failed",
      )
      self.unreadable[session_id] = "boundary_current_failed"
      self.pending_errors.push(
        "boundary record failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", " +
        core_shadow_error_label(error),
      )
      return
    }
  }
  let prev_raw : Array[@kernel.Message]? = match
    self.last_commit.get(session_id) {
    Some(c) if c.run_id == run_id &&
      c.raw_messages.length() == current_messages.length() =>
      Some(c.raw_messages)
    _ => None
  }
  let is_same = match prev_raw {
    Some(raw) => core_shadow_messages_equal(raw, messages)
    None => core_shadow_messages_equal(current_messages, messages)
  }
  if metadata_update is None && is_same {
    self.last_commit[session_id] = {
      run_id,
      revision: committed_revision,
      savepoint_id,
      raw_messages: messages,
    }
    if is_terminal {
      self.state[session_id] = Complete
    }
    return
  }
  let is_prefix = if is_same {
    true
  } else {
    match prev_raw {
      Some(raw) => core_shadow_messages_is_prefix(raw, messages)
      None => core_shadow_messages_is_prefix(current_messages, messages)
    }
  }
  let recorded : Result[Int32, CoreVersionError] = Ok(
    if is_prefix {
      let tail = messages[current_messages.length():].to_owned()
      self.store.append(session_id, tail, metadata)
    } else {
      self.store.rewrite(session_id, messages, metadata)
    },
  ) catch {
    error => Err(error)
  }
  match recorded {
    Ok(_) => {
      if metadata_update is Some(_) {
        self.metadata[session_id] = @message_snapshot.snapshot_metadata(
          metadata,
        )
      }
      self.last_commit[session_id] = {
        run_id,
        revision: committed_revision,
        savepoint_id,
        raw_messages: messages,
      }
      if is_terminal {
        self.state[session_id] = Complete
      }
    }
    Err(error) => {
      self.state[session_id] = Stopped(run_id~, reason="boundary_record_failed")
      self.unreadable[session_id] = "boundary_record_failed"
      self.pending_errors.push(
        "boundary record failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", " +
        core_shadow_error_label(error),
      )
    }
  }
}

///|
/// Update metadata for the terminal transcript already recorded by the
/// boundary sink. Only a same-run Tracking or a Complete whose last commit is
/// this run is eligible; conflict/stopped/missing never recover.
pub fn CoreFacts::record_terminal(
  self : CoreFacts,
  session_id : String,
  run_id : String,
  messages : Array[@kernel.Message],
  metadata : Map[String, Json],
) -> Result[Unit, String] {
  let eligible = match self.state.get(session_id) {
    Some(Tracking(run_id=state_run)) =>
      if state_run == run_id {
        true
      } else {
        return Err("terminal run does not match the current shadow run")
      }
    Some(Complete) =>
      match self.last_commit.get(session_id) {
        Some(commit) =>
          if commit.run_id == run_id {
            true
          } else {
            return Err("terminal run does not match the last committed run")
          }
        None => false
      }
    _ => false
  }
  if !eligible {
    return Ok(())
  }
  let current_messages : Result[Array[@kernel.Message], CoreVersionError] = Ok(
    self.store.head_messages_readonly(session_id),
  ) catch {
    error => Err(error)
  }
  let current_messages = match current_messages {
    Ok(value) => value
    Err(error) =>
      return Err(
        "terminal current failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", " +
        core_shadow_error_label(error),
      )
  }
  let matches_committed = match self.last_commit.get(session_id) {
    Some(c) if c.run_id == run_id &&
      c.raw_messages.length() == current_messages.length() &&
      core_shadow_messages_equal(c.raw_messages, messages) => true
    _ => core_shadow_messages_equal(current_messages, messages)
  }
  if !matches_committed {
    self.state[session_id] = Stopped(run_id~, reason="terminal_body_mismatch")
    self.unreadable[session_id] = "terminal_body_mismatch"
    return Err(
      "terminal body does not match the committed core: run=" +
      @diagnostic.safe_error_label(run_id) +
      ", session=" +
      @diagnostic.safe_error_label(session_id),
    )
  }
  let updated : Result[Int32, CoreVersionError] = Ok(
    self.store.append(session_id, [], metadata),
  ) catch {
    error => Err(error)
  }
  match updated {
    Ok(_) => {
      self.mark_complete(session_id)
      Ok(())
    }
    Err(error) => {
      self.state[session_id] = Stopped(
        run_id~,
        reason="terminal_metadata_failed",
      )
      self.unreadable[session_id] = "terminal_metadata_failed"
      Err(
        "terminal metadata update failed: run=" +
        @diagnostic.safe_error_label(run_id) +
        ", session=" +
        @diagnostic.safe_error_label(session_id) +
        ", " +
        core_shadow_error_label(error),
      )
    }
  }
}

///|
pub fn messages_equal(
  left : Array[@kernel.Message],
  right : Array[@kernel.Message],
) -> Bool {
  core_shadow_messages_equal(left, right)
}

///|
fn core_shadow_messages_equal(
  left : Array[@kernel.Message],
  right : Array[@kernel.Message],
) -> Bool {
  if physical_equal(left, right) {
    return true
  }
  if left.length() != right.length() {
    return false
  }
  for i in 0..<left.length() {
    if !physical_equal(left[i], right[i]) && left[i] != right[i] {
      return false
    }
  }
  true
}

///|
fn core_shadow_messages_is_prefix(
  prefix : Array[@kernel.Message],
  full : Array[@kernel.Message],
) -> Bool {
  if physical_equal(prefix, full) {
    return true
  }
  if prefix.length() > full.length() {
    return false
  }
  for i in 0..<prefix.length() {
    if !physical_equal(prefix[i], full[i]) && prefix[i] != full[i] {
      return false
    }
  }
  true
}

///|
fn core_shadow_error_label(error : CoreVersionError) -> String {
  match error {
    UnknownSession(sid~) =>
      "UnknownSession(sid=" + @diagnostic.safe_error_label(sid) + ")"
    SessionExists(sid~) =>
      "SessionExists(sid=" + @diagnostic.safe_error_label(sid) + ")"
    UnknownVersion(sid~, version~) =>
      "UnknownVersion(sid=" +
      @diagnostic.safe_error_label(sid) +
      ", version=" +
      version.to_string() +
      ")"
    PrefixOutOfRange(sid~, version~, prefix~, available~) =>
      "PrefixOutOfRange(sid=" +
      @diagnostic.safe_error_label(sid) +
      ", version=" +
      version.to_string() +
      ", prefix=" +
      prefix.to_string() +
      ", available=" +
      available.to_string() +
      ")"
  }
}
