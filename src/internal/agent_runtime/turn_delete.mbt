///|
pub async fn AgentRuntime::delete_session(
  self : AgentRuntime,
  session_id : String,
) -> Unit raise @error.AgentError {
  self.run_admitted_operation(session_id, Delete, async fn(
    admission,
  ) -> Unit raise @error.AgentError {
    self.run_delete_operation(admission)
  })
}

///|
async fn AgentRuntime::run_delete_operation(
  self : AgentRuntime,
  admission : OperationAdmission,
) -> Unit raise @error.AgentError {
  let session_id = admission.session_id
  self.ensure_agent_running()
  self.notify_start_if_first()
  let identity = admission.identity
  defer self.drain_core_facts_errors()
  self.task_runtime.begin_operation(
    session_id,
    identity.run_id,
    identity.turn_id,
  )
  let scope = identity.scope()
  if session_id == "" {
    let reason = "invalid empty session id"
    self.emit_turn_event(
      Some(scope),
      OperationFinalized(operation="delete", outcome="failed", detail=reason),
    )
    raise @session_output.contextualize_session_error(
      Conflict(reason),
      session_id,
      "delete_session",
    )
  }
  if !self.sessions.is_empty() {
    let deleted : Result[Unit, @error.AgentError] = Ok(
      @session_output.delete_all(self.sessions, session_id, "delete_session"),
    ) catch {
      error => Err(error)
    }
    match deleted {
      Ok(_) => ()
      Err(error) => {
        let detail = @diagnostic.bounded_error_label(error.to_string(), 512)
        self.emit_turn_event(
          Some(scope),
          OperationFinalized(operation="delete", outcome="failed", detail~),
        )
        raise error
      }
    }
  }
  self.wakeup.clear_if_active(session_id)
  self.session_output.discard_session(session_id)
  self.core_facts.evict_session(session_id)
  self.progress.remove(session_id)
  self.puppet.clear_context_state(session_id)
  self.memory_inbound_attempted.remove(session_id)
  self.emit_turn_event(
    Some(scope),
    OperationFinalized(operation="delete", outcome="completed", detail=""),
  )
}

///|
pub async fn AgentRuntime::list_sessions(
  self : AgentRuntime,
  limit? : Int32,
) -> Array[@port.SessionItem] raise @error.AgentError {
  self.ensure_agent_running()
  match self.sessions {
    [] => []
    [first, ..] => {
      let items = first.list(limit?) catch {
        error =>
          raise @session_output.contextualize_session_error(
            error, "", "list_sessions",
          )
      }
      items.map(fn(item) {
        {
          id: item.id,
          metadata: @message_snapshot.snapshot_metadata(item.metadata),
        }
      })
    }
  }
}
