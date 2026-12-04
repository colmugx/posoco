/// Run lifecycle branches: Start, phase gates, suspend/resume, cancel and terminal transitions.

///|
fn reduce_post_terminal(
  state : RunState,
  input : RunInput,
) -> ReduceOutput raise KernelError {
  let event : KernelEvent = InputRejected(
    input_kind=input.kind(),
    reason="Run is already Terminal",
  )
  let next_state = state.transition(
    phase=Terminal,
    transcript=state.transcript(),
    pending_effects=[], // already empty
    next_event_sequence=next_seq(state),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=state.outcome(),
    completed_tool_results=Map::from_array([]),
    tool_call_positions=Map::from_array([]),
    suspension_requirement=None,
  )
  reduce_output(next_state, [], [event])
}

///|
fn reduce_initializing(
  state : RunState,
  catalog : ToolCatalogSnapshot,
  input : RunInput,
) -> ReduceOutput raise KernelError {
  match input {
    Start(payload~) => reduce_start(state, catalog, payload)
    _ => reject_input(state, input, "Initializing only accepts Start")
  }
}

///|
fn reduce_start(
  state : RunState,
  catalog : ToolCatalogSnapshot,
  payload : StartPayload,
) -> ReduceOutput raise KernelError {
  if catalog.version() != payload.catalog_version {
    return reduce_invariant_violation(
      state,
      StaleSnapshot(expected=payload.catalog_version, actual=catalog.version()),
    )
  }
  let transcript = @kernel.Transcript::from_array(payload.initial_messages)
  let run_started : KernelEvent = RunStarted(details={
    run_id: state.run_id(),
    session_id: state.session_id(),
  })
  let next_state = state.transition(
    phase=ReadyForModel,
    transcript~,
    pending_effects=[],
    next_event_sequence=next_seq(state),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=ModelStepId::first(),
    catalog_version=Some(payload.catalog_version),
    budget_consumed=state.budget_consumed(),
    outcome=None,
    suspension_requirement=None,
  )
  reduce_output(next_state, [], [run_started])
}

///|
fn reduce_ready_for_model(
  state : RunState,
  _catalog : ToolCatalogSnapshot,
  input : RunInput,
) -> ReduceOutput raise KernelError {
  match input {
    CancelRequested(payload~) => reduce_cancel_ready(state, payload.detail)
    DeadlineReached(_) => reduce_terminal_fail(state, DeadlineReached)
    BudgetExhausted(payload~) =>
      reduce_terminal_fail(state, BudgetExhausted(dimension=payload.dimension))
    SuspendRequested(_) =>
      reject_input(state, input, "ReadyForModel: nothing to suspend")
    ModelCompleted(_)
    | ModelCompletedContinue(_)
    | ModelFailed(_)
    | ToolCompleted(_)
    | ToolFailed(_) =>
      reject_input(state, input, "ReadyForModel: no pending effect to complete")
    Resume(_) => reject_input(state, input, "ReadyForModel: not suspended")
    Start(_) => reject_input(state, input, "ReadyForModel: already started")
    TranscriptRewrite(payload~) => reduce_transcript_rewrite(state, payload)
    SteerAppended(payload~) => reduce_steer_appended(state, payload)
  }
}

///|
fn reduce_suspended(
  state : RunState,
  _catalog : ToolCatalogSnapshot,
  input : RunInput,
) -> ReduceOutput raise KernelError {
  match input {
    Resume(_) => {
      let next_step_id = state.current_model_step_id().next()
      let resumed : KernelEvent = RunResumed(model_step_id=next_step_id)
      let next_state = state.transition(
        phase=ReadyForModel,
        transcript=state.transcript(),
        pending_effects=[],
        next_event_sequence=next_seq(state),
        next_effect_id=state.next_effect_id(),
        current_model_step_id=next_step_id,
        catalog_version=None,
        budget_consumed=state.budget_consumed(),
        outcome=None,
        suspension_requirement=None,
      )
      reduce_output(next_state, [], [resumed])
    }
    CancelRequested(payload~) => reduce_cancel_ready(state, payload.detail)
    DeadlineReached(_) => reduce_terminal_fail(state, DeadlineReached)
    BudgetExhausted(payload~) =>
      reduce_terminal_fail(state, BudgetExhausted(dimension=payload.dimension))
    Start(_)
    | SuspendRequested(_)
    | ModelCompleted(_)
    | ModelCompletedContinue(_)
    | ModelFailed(_)
    | ToolCompleted(_)
    | ToolFailed(_)
    | TranscriptRewrite(_) =>
      reject_input(
        state, input, "Suspended: only Resume/Cancel/Deadline/Budget legal",
      )
    SteerAppended(_) =>
      reject_input(
        state, input, "Suspended: run is not executing; steer lands at the next step boundary",
      )
  }
}

///|
fn reduce_suspend(
  state : RunState,
  requirement : SuspensionRequirement,
) -> ReduceOutput raise KernelError {
  let pending = state.pending_effects()
  let effects : Array[Effect] = []
  let events : Array[KernelEvent] = []
  if !pending.is_empty() {
    let cancel_effect_id = state.next_effect_id()
    let cancel_payload : CancelOutstandingPayload = {
      effect_ids: FixedArray::from_array(pending.map(fn(e) { e.effect_id() })),
      reason: HostRequested(detail=None),
    }
    effects.push(
      CancelOutstanding(effect_id=cancel_effect_id, payload=cancel_payload),
    )
    events.push(
      CancelRequested(
        effect_ids=Array::from_iter(cancel_payload.effect_ids.iter()),
        reason=HostRequested(detail=None),
      ),
    )
  }
  events.push(
    RunSuspended(requirement~, model_step_id=state.current_model_step_id()),
  )
  let next_state = state.transition(
    phase=Suspended,
    transcript=state.transcript(),
    pending_effects=[],
    next_event_sequence=advance_seq_by(state, events.length()),
    next_effect_id=state.next_effect_id().add(effects.length()),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=None,
    completed_tool_results=Map::from_array([]),
    tool_call_positions=Map::from_array([]),
    suspension_requirement=Some(requirement),
  )
  reduce_output(next_state, effects.copy(), events)
}

///|
fn reduce_cancel_ready(
  state : RunState,
  detail : String?,
) -> ReduceOutput raise KernelError {
  let reason : CancelReason = HostRequested(detail~)
  reduce_terminal_cancel(state, reason)
}

///|
fn reduce_cancel_tool_facts(
  state : RunState,
) -> (RunState, Array[KernelEvent]) raise KernelError {
  let staged = state.completed_tool_results.copy()
  let markers : Array[KernelEvent] = []
  for effect in state.pending_effects() {
    match effect {
      ExecuteTool(effect_id=_, payload=ep) => {
        let outcome : @kernel.ToolOutcome = RuntimeFailure(
          error_category="Cancelled",
          message="tool call interrupted before completion",
        )
        let position = match
          state.tool_call_positions.get(ep.call_id.to_string()) {
          Some(p) => p
          None => missing_tool_position
        }
        if ep.parent is None {
          staged[ep.call_id.to_string()] = (ep.tool_name, outcome, position)
        }
        let call : @kernel.ToolCall = {
          call_id: ep.call_id,
          name: ep.tool_name,
          arguments: ep.arguments,
        }
        markers.push(
          match ep.parent {
            Some((parent, _, _)) =>
              ToolChildAbandoned(call~, parent_effect_id=parent)
            None => ToolCompleted(call~, outcome~, parent_effect_id=None)
          },
        )
      }
      _ => ()
    }
  }
  if staged.is_empty() {
    return (state, [])
  }
  let (committed_transcript, committed_tool_results) = commit_tool_wave(
    state.transcript(),
    state.tool_call_positions,
    staged,
    state.tool_results,
  )
  let with_facts = state
    .transition(
      phase=state.phase(),
      transcript=committed_transcript,
      pending_effects=state.pending_effects(),
      next_event_sequence=state.next_event_sequence(),
      next_effect_id=state.next_effect_id(),
      current_model_step_id=state.current_model_step_id(),
      catalog_version=None,
      budget_consumed=state.budget_consumed(),
      outcome=state.outcome(),
      completed_tool_results=Map::from_array([]),
      tool_call_positions=Map::from_array([]),
      suspension_requirement=state.suspension_requirement(),
    )
    .with_tool_results(committed_tool_results)
  (with_facts, markers)
}

///|
fn reduce_cancel_with_pending(
  state : RunState,
  detail : String?,
) -> ReduceOutput raise KernelError {
  let pending = state.pending_effects()
  let reason : CancelReason = HostRequested(detail~)
  let effects : Array[Effect] = []
  let events : Array[KernelEvent] = []
  if !pending.is_empty() {
    let cancel_effect_id = state.next_effect_id()
    let cancel_payload : CancelOutstandingPayload = {
      effect_ids: FixedArray::from_array(pending.map(fn(e) { e.effect_id() })),
      reason,
    }
    effects.push(
      CancelOutstanding(effect_id=cancel_effect_id, payload=cancel_payload),
    )
    events.push(
      CancelRequested(
        effect_ids=Array::from_iter(cancel_payload.effect_ids.iter()),
        reason~,
      ),
    )
  }
  let (fact_state, marker_events) = reduce_cancel_tool_facts(state)
  for event in marker_events {
    events.push(event)
  }
  let terminal_state = fact_state.transition(
    phase=Terminal,
    transcript=fact_state.transcript(),
    pending_effects=[],
    next_event_sequence=advance_seq_by(state, events.length() + 1),
    next_effect_id=state.next_effect_id().add(effects.length()),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=Some(Cancelled(reason~)),
    completed_tool_results=Map::from_array([]),
    tool_call_positions=Map::from_array([]),
    suspension_requirement=None,
  )
  events.push(RunCancelled(reason~))
  reduce_output(terminal_state, effects.copy(), events)
}

///|
fn reduce_terminal_fail_with_pending(
  state : RunState,
  reason : FailureReason,
  cancel_reason : CancelReason,
) -> ReduceOutput raise KernelError {
  let pending = state.pending_effects()
  if pending.is_empty() {
    return reduce_terminal_fail(state, reason)
  }
  let cancel_effect_id = state.next_effect_id()
  let cancel_payload : CancelOutstandingPayload = {
    effect_ids: FixedArray::from_array(pending.map(fn(e) { e.effect_id() })),
    reason: cancel_reason,
  }
  let effects : Array[Effect] = [
    CancelOutstanding(effect_id=cancel_effect_id, payload=cancel_payload),
  ]
  let events : Array[KernelEvent] = [
    CancelRequested(
      effect_ids=Array::from_iter(cancel_payload.effect_ids.iter()),
      reason=cancel_reason,
    ),
    RunFailed(reason~),
  ]
  let terminal_state = state.transition(
    phase=Terminal,
    transcript=state.transcript(),
    pending_effects=[],
    next_event_sequence=advance_seq_by(state, events.length()),
    next_effect_id=state.next_effect_id().add(1),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=Some(Failed(reason~)),
    completed_tool_results=Map::from_array([]),
    tool_call_positions=Map::from_array([]),
    suspension_requirement=None,
  )
  reduce_output(terminal_state, effects, events)
}

///|
fn reduce_terminal_fail(
  state : RunState,
  reason : FailureReason,
) -> ReduceOutput raise KernelError {
  reduce_terminal_fail_with(
    state,
    state.transcript(),
    state.budget_consumed(),
    reason,
    [],
  )
}

///|
fn reduce_terminal_fail_with(
  state : RunState,
  transcript : @kernel.Transcript,
  budget_consumed : BudgetConsumed,
  reason : FailureReason,
  pre_events : Array[KernelEvent],
  completed_tool_results~ : Map[
    String,
    (@kernel.ToolName, @kernel.ToolOutcome, Int32),
  ] = Map::from_array([]),
  tool_call_positions~ : Map[String, Int32] = Map::from_array([]),
) -> ReduceOutput raise KernelError {
  let events : Array[KernelEvent] = []
  for e in pre_events {
    events.push(e)
  }
  let terminal_state = state.transition(
    phase=Terminal,
    transcript~,
    pending_effects=[],
    next_event_sequence=advance_seq_by(state, events.length() + 1),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed~,
    outcome=Some(Failed(reason~)),
    completed_tool_results~,
    tool_call_positions~,
    suspension_requirement=None,
  )
  events.push(RunFailed(reason~))
  reduce_output(terminal_state, [], events)
}

///|
fn reduce_terminal_cancel(
  state : RunState,
  reason : CancelReason,
) -> ReduceOutput raise KernelError {
  let (fact_state, markers) = reduce_cancel_tool_facts(state)
  let events : Array[KernelEvent] = []
  for marker in markers {
    events.push(marker)
  }
  events.push(RunCancelled(reason~))
  let terminal_state = fact_state.transition(
    phase=Terminal,
    transcript=fact_state.transcript(),
    pending_effects=[],
    next_event_sequence=advance_seq_by(state, events.length()),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=Some(Cancelled(reason~)),
    completed_tool_results=Map::from_array([]),
    tool_call_positions=Map::from_array([]),
    suspension_requirement=None,
  )
  reduce_output(terminal_state, [], events)
}

///|
fn reduce_invariant_violation(
  state : RunState,
  category : InvariantCategory,
) -> ReduceOutput raise KernelError {
  reduce_terminal_fail(state, InvariantViolation(category~))
}

///|
fn reject_input(
  state : RunState,
  input : RunInput,
  reason : String,
) -> ReduceOutput raise KernelError {
  let event : KernelEvent = InputRejected(input_kind=input.kind(), reason~)
  let next_state = state.transition(
    phase=state.phase(),
    transcript=state.transcript(),
    pending_effects=state.pending_effects(),
    next_event_sequence=next_seq(state),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed=state.budget_consumed(),
    outcome=state.outcome(),
    suspension_requirement=state.suspension_requirement(),
  )
  reduce_output(next_state, [], [event])
}

///|
fn reduce_transcript_rewrite(
  state : RunState,
  payload : TranscriptRewritePayload,
) -> ReduceOutput raise KernelError {
  let transcript = @kernel.Transcript::from_array(payload.rewritten_messages)
  let event : KernelEvent = TranscriptRewritten(
    messages_before=state.transcript().length(),
    messages_after=transcript.length(),
    reason=payload.reason,
  )
  let new_positions = match state.phase() {
    AwaitingTools => build_tool_call_ledger(transcript)
    _ => Map::from_array([])
  }
  let reindexed_results : Map[
    String,
    (@kernel.ToolName, @kernel.ToolOutcome, Int32),
  ] = match state.phase() {
    AwaitingTools => {
      let updated : Map[String, (@kernel.ToolName, @kernel.ToolOutcome, Int32)] = Map::from_array([],
      )
      for call_id, entry in state.completed_tool_results {
        let (tool_name, outcome, _) = entry
        let pos = match new_positions.get(call_id) {
          Some(p) => p
          None => missing_tool_position
        }
        updated[call_id] = (tool_name, outcome, pos)
      }
      updated
    }
    _ => Map::from_array([])
  }
  let next_state = state.transition(
    phase=state.phase(),
    transcript~,
    pending_effects=state.pending_effects(),
    next_event_sequence=next_seq(state),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    budget_consumed={ ..state.budget_consumed(), last_context_tokens: None, },
    outcome=state.outcome(),
    completed_tool_results=reindexed_results,
    tool_call_positions=new_positions,
    suspension_requirement=state.suspension_requirement(),
  )
  reduce_output(next_state, [], [event])
}

///|
fn reduce_steer_appended(
  state : RunState,
  payload : SteerAppendedPayload,
) -> ReduceOutput raise KernelError {
  append_step_messages(
    state,
    [payload.message],
    UserMessageAppended(command_id=payload.command_id, message=payload.message),
  )
}

///|
pub fn append_step_context(
  state : RunState,
  messages : Array[@kernel.Message],
) -> ReduceOutput raise KernelError {
  if state.phase() != ReadyForModel {
    raise IllegalTransition(
      run_id=state.run_id(),
      phase=state.phase().to_string(),
      input_kind="append_step_context",
      detail="step context is only valid in ReadyForModel",
    )
  }
  append_step_messages(
    state,
    messages,
    StepContextAppended(message_count=messages.length()),
  )
}

///|
fn append_step_messages(
  state : RunState,
  tail : Array[@kernel.Message],
  event : KernelEvent,
) -> ReduceOutput raise KernelError {
  let messages = state.transcript().messages_snapshot()
  messages.append(tail)
  let transcript = @kernel.Transcript::from_array(messages)
  let next_state = state.transition(
    phase=state.phase(),
    transcript~,
    pending_effects=state.pending_effects(),
    next_event_sequence=next_seq(state),
    next_effect_id=state.next_effect_id(),
    current_model_step_id=state.current_model_step_id(),
    catalog_version=None,
    // The last context reading described a shorter transcript; auto-compact
    // must not decide on a stale occupancy.
    budget_consumed={ ..state.budget_consumed(), last_context_tokens: None, },
    outcome=state.outcome(),
    suspension_requirement=state.suspension_requirement(),
  )
  reduce_output(next_state, [], [event])
}
