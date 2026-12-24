///|
priv struct ChildReply {
  ready : @cond_var.Cond
  mut result : @kernel.InvocationResult?
  mut effect_id : EffectId?
  mut started : Bool
}

///|
fn ChildReply::finish(
  self : ChildReply,
  result : @kernel.InvocationResult,
) -> Unit {
  if self.result is None {
    self.result = Some(result)
    self.ready.broadcast()
  }
}

///|
priv enum ToolTreeMessage {
  Request(EffectId, String, Json, ChildReply)
  Finished(Effect, Result[RunInput, PuppetError])
  Abort
  /// The operation's captured bindings gained hard-revoked names.
  Revocations
}

///|
priv struct ToolTree {
  queue : @aqueue.Queue[ToolTreeMessage]
  active : Ref[Bool]
  scopes : Map[Int32, Ref[Bool]]
  replies : Array[ChildReply]
  child_replies : Map[Int32, ChildReply]
  waiting : Map[Int32, Effect]
  running : Map[Int32, Effect]
  executing : Map[Int32, EffectId]
  cancellations : Map[Int32, CancelDisposition]
  /// Parent completions whose executor returned while children were still
  /// pending in RunState. Committed once all children settle so the reducer's
  /// parent-after-children invariant always holds.
  deferred_completions : Map[Int32, (Effect, RunInput)]
  mut cleanup_error : String?
}

///|
fn ToolTree::close(self : ToolTree) -> Unit {
  self.active.val = false
  for reply in self.replies {
    reply.finish(
      Interrupted(
        reason="tool execution scope ended",
        cancellation=if reply.started {
          match reply.effect_id {
            Some(id) =>
              self.cancellations.get(id.to_int()).unwrap_or(NotPropagated)
            None => NotPropagated
          }
        } else {
          AlreadySettled
        },
        side_effects_possible=reply.started,
      ),
    )
  }
}

///|
fn ToolTree::launch(
  self : ToolTree,
  group : @async.TaskGroup,
  effect : Effect,
  context : ExecutionContext,
  owners : Map[String, Array[String]],
) -> Unit {
  guard effect is ExecuteTool(effect_id~, payload~) else {
    abort("tool tree received a non-tool effect")
  }
  self.executing[effect_id.to_int()] = effect_id
  self.running[effect_id.to_int()] = effect
  if self.child_replies.get(effect_id.to_int()) is Some(reply) {
    reply.started = true
  }
  let live = Ref(true)
  self.scopes[effect_id.to_int()] = live
  let allowed = owners.get(payload.owner.to_string()).unwrap_or([]).copy()
  let revoked = fn() {
    match context.revocations {
      Some(facts) => self.is_revoked(effect_id, facts)
      None => false
    }
  }
  let scope : @kernel_exec.ToolExecutionScope = {
    invocation: {
      session_id: context.session_id,
      run_id: context.run_id,
      effect_id: Some(effect_id),
      pressure: None,
    },
    parent_effect_id: payload.parent.map(p => p.0),
    root_effect_id: payload.parent.map(p => p.1).unwrap_or(effect_id),
    active: fn() { self.active.val && live.val },
    before_start: fn() {
      if revoked() {
        if context.launch_gate is Some(gate) {
          gate.record_refusal(
            context.run_id.to_string(),
            effect_id.to_int(),
            Revoked,
          )
        }
        Some(Revoked)
      } else {
        None
      }
    },
    tools: fn() {
      if !self.active.val || !live.val || revoked() {
        return []
      }
      context.catalog
      .definitions()
      .filter(def => {
        !(def.exposure is Disabled) && allowed.contains(def.owner.to_string())
      })
      .map(def => {
        ..def,
        input_schema: @message_snapshot.snapshot_json(def.input_schema),
      })
    },
    invoke: async fn(name, arguments) {
      if !self.active.val || !live.val || revoked() {
        return Interrupted(
          reason="parent tool has settled or been revoked",
          cancellation=AlreadySettled,
          side_effects_possible=false,
        )
      }
      let reply = ChildReply::{
        ready: Cond(),
        result: None,
        effect_id: None,
        started: false,
      }
      self.replies.push(reply)
      self.queue.put(
        Request(
          effect_id,
          name,
          @message_snapshot.snapshot_json(arguments),
          reply,
        ),
      )
      while reply.result is None {
        reply.ready.wait()
      }
      reply.result.unwrap()
    },
  }
  let child_context = { ..context, tool_scope: Some(scope), }
  group.spawn_bg(async fn() {
    defer {
      live.val = false
    }
    let attempted : Result[RunInput, PuppetError] = Ok(
      execute_one(effect, child_context, None),
    ) catch {
      error => Err(error)
    }
    live.val = false
    self.queue.put(Finished(effect, attempted))
  })
}

///|
async fn Puppet::execute_tool_tree(
  self : Puppet,
  wave : Array[Effect],
  initial : RunState,
  context : ExecutionContext,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  snap : TurnSnapshot,
  hook_scope : @types.EventScope,
) -> PumpStep raise PuppetError {
  let tree = ToolTree::{
    queue: Queue(kind=Unbounded),
    active: Ref(true),
    scopes: Map::from_array([]),
    replies: [],
    child_replies: Map::from_array([]),
    waiting: Map::from_array([]),
    running: Map::from_array([]),
    executing: Map::from_array([]),
    cancellations: Map::from_array([]),
    deferred_completions: Map::from_array([]),
    cleanup_error: None,
  }
  defer tree.close()
  let mut state = initial
  let roots : Map[Int32, RunInput] = Map::from_array([])
  let returning = Ref(false)
  let aborted = Ref(false)
  let returned : Ref[PumpStep?] = Ref(None)
  let attempted : Result[PumpStep, PuppetError] = Ok(
    {
      @async.with_task_group(async fn(group) {
        group.add_defer(() => {
          if !returning.val {
            @async.protect_from_cancel(async fn() { tree.cleanup(context) })
          }
        })
        for effect in wave {
          tree.launch(group, effect, context, self.config.tool_call_owners)
        }
        // Cancellation and completions share one FIFO. Racing a destructive
        // queue.get against abort can dequeue and then discard a real completion.
        group.spawn_bg(async fn() {
          await_abort_requested(context.mailbox)
          tree.queue.put(Abort)
        })
        match context.revocations {
          Some(facts) => {
            let mut seen = facts.generation()
            group.spawn_bg(async fn() {
              while true {
                seen = facts.wait_change(seen)
                tree.queue.put(Revocations)
              }
            })
          }
          None => ()
        }
        while roots.length() < wave.length() ||
              !tree.child_replies.is_empty() ||
              !tree.deferred_completions.is_empty() {
          match tree.queue.get() {
            Abort => {
              returning.val = true
              aborted.val = true
              returned.val = Some(ContinueWith(state))
              group.return_immediately()
              return
            }
            Revocations => {
              // The cancellation report is the fact; a raised cleanup failure is
              // preserved as the tree's primary error instead of being dropped.
              let attempted : Result[Unit, PuppetError] = Ok(
                cancel_revoked_effects(tree, context),
              ) catch {
                error => Err(tool_tree_error(error))
              }
              guard attempted is Ok(_) else {
                returning.val = true
                let error = attempted.unwrap_err()
                if tree.cleanup_error is Some(detail) {
                  raise ExecutionCleanupFailed(primary=error, detail~)
                }
                raise error
              }
            }
            Request(parent_id, name, arguments, reply) => {
              let parent_live = tree.scopes.get(parent_id.to_int())
              let parent_revoked = match context.revocations {
                Some(facts) => tree.is_revoked(parent_id, facts)
                None => false
              }
              if parent_live is None ||
                !parent_live.unwrap().val ||
                parent_revoked {
                reply.finish(
                  Interrupted(
                    reason="parent tool has settled",
                    cancellation=AlreadySettled,
                    side_effects_possible=false,
                  ),
                )
                continue
              }
              let parent = match
                @kernel_exec.find_tool_effect(
                  state.pending_effects(),
                  parent_id,
                ) {
                Some(found) => found
                None => {
                  reply.finish(
                    Interrupted(
                      reason="parent tool has settled",
                      cancellation=AlreadySettled,
                      side_effects_possible=false,
                    ),
                  )
                  continue
                }
              }
              let allowed = self.config.tool_call_owners
                .get(parent.owner.to_string())
                .unwrap_or([])
              let (declared, effect, pre_rejection) = @kernel_exec.declare_tool_child(
                state,
                context.catalog,
                parent_id,
                @kernel.ToolName::unchecked(name),
                arguments,
                allowed,
                self.config.max_tool_depth,
              ) catch {
                error =>
                  raise ReducerInvariantViolation(
                    category=IllegalPhase(
                      phase="child admission",
                      detail=error.to_string(),
                    ),
                  )
              }
              state = declared.next_state()
              self.commit_boundary(
                state,
                ToolCommitted,
                declared.events(),
                dispatcher,
                context.run_id,
                turn_id,
                context.session_id,
                "sp_child_declared_" + effect.effect_id().to_int().to_string(),
              )
              guard effect is ExecuteTool(effect_id~, payload~) else {
                abort("child declaration did not produce ExecuteTool")
              }
              reply.effect_id = Some(effect_id)
              let mut call : ToolCall = payload.tool_call()
              let mut rejection = pre_rejection
              let mut consent_scope : String? = None
              if rejection is None {
                let contenders : Array[async () -> FinalizedToolCall?] = [
                  async fn() {
                    Some(
                      finalize_tool_call(
                        context.catalog,
                        self.config.hooks,
                        call,
                        direct=false,
                        revocations?=self.tool_revocations,
                      ),
                    )
                  },
                  async fn() {
                    await_abort_requested(context.mailbox)
                    None
                  },
                ]
                if context.revocations is Some(facts) {
                  contenders.push(async fn() {
                    let mut seen = facts.generation()
                    while !tree.is_revoked(parent_id, facts) &&
                          !facts.is_revoked(call.name.to_string()) {
                      seen = facts.wait_change(seen)
                    }
                    Some({
                      call,
                      consent_scope: None,
                      rejection: Some(
                        NotExecuted(
                          reason=Revoked,
                          original_call_id=call.call_id,
                        ),
                      ),
                    })
                  })
                }
                let finalized = @async.any(contenders)
                guard finalized is Some(finalized) else {
                  returning.val = true
                  aborted.val = true
                  returned.val = Some(ContinueWith(state))
                  group.return_immediately()
                  return
                }
                call = finalized.call
                consent_scope = finalized.consent_scope
                rejection = match finalized.rejection {
                  Some(rejected) => Some(rejected)
                  None =>
                    @kernel_exec.validate_tool_child(
                      context.catalog,
                      parent,
                      call,
                      allowed,
                    )
                }
              }
              let owner = context.catalog
                .find(call.name)
                .map(e => e.definition.owner)
                .unwrap_or(payload.owner)
              let final_effect : Effect = ExecuteTool(effect_id~, payload={
                ..payload,
                tool_name: call.name,
                arguments: @message_snapshot.snapshot_json(call.arguments),
                owner,
              })
              let pending = state
                .pending_effects()
                .map(e => {
                  if e.effect_id() == effect_id {
                    final_effect
                  } else {
                    e
                  }
                })
              state = state.transition(
                phase=AwaitingTools,
                transcript=state.transcript(),
                pending_effects=pending,
                next_event_sequence=state.next_event_sequence(),
                next_effect_id=state.next_effect_id(),
                current_model_step_id=state.current_model_step_id(),
                catalog_version=None,
                budget_consumed=state.budget_consumed(),
                outcome=None,
                suspension_requirement=None,
              ) catch {
                error =>
                  raise ReducerInvariantViolation(
                    category=IllegalPhase(
                      phase="child finalization",
                      detail=error.to_string(),
                    ),
                  )
              }
              if rejection is Some(outcome) {
                state = self.complete_child(
                  state, effect_id, call, outcome, dispatcher, turn_id, context,
                  hook_scope,
                )
                reply.finish(Completed(outcome))
              } else {
                let parent_revoked_now = match context.revocations {
                  Some(facts) => tree.is_revoked(parent_id, facts)
                  None => false
                }
                if !parent_live.unwrap().val || parent_revoked_now {
                  state = self.settle_abandoned_child(
                    tree,
                    state,
                    final_effect,
                    revoked=parent_revoked_now,
                    explicit_reply=Some(reply),
                    dispatcher,
                    turn_id,
                    context,
                    hook_scope,
                  )
                  state = self.finalize_deferred_parents(
                    tree, state, roots, dispatcher, turn_id, context, hook_scope,
                  )
                } else {
                  self.commit_boundary(
                    state,
                    ToolCommitted,
                    [
                      ToolCallApproved(
                        model_step_id=payload.model_step_id,
                        call~,
                        consent_scope~,
                      ),
                    ],
                    dispatcher,
                    context.run_id,
                    turn_id,
                    context.session_id,
                    "sp_child_approved_" + effect_id.to_int().to_string(),
                  )
                  tree.child_replies[effect_id.to_int()] = reply
                  tree.waiting[effect_id.to_int()] = final_effect
                }
              }
            }
            Finished(effect, attempted) => {
              let input = match attempted {
                Ok(input) => input
                Err(error) => raise error
              }
              guard effect is ExecuteTool(effect_id~, payload~) else {
                abort("non-tool completion")
              }
              tree.executing.remove(effect_id.to_int())
              // A later journal failure cannot undo the executor's return.
              tree.cancellations[effect_id.to_int()] = AlreadySettled
              state = self.settle_waiting_children(
                tree, state, effect_id, dispatcher, turn_id, context, hook_scope,
              )
              if has_pending_child(state, effect_id) {
                raise EffectExecutionFailed(
                  phase="tool completion",
                  cause="parent returned before joining its child",
                )
              } else {
                tree.running.remove(effect_id.to_int())
                if payload.parent is None {
                  roots[effect_id.to_int()] = input
                } else {
                  state = self.commit_child_completion(
                    tree, state, effect_id, input, dispatcher, turn_id, context,
                    hook_scope,
                  )
                  state = self.finalize_deferred_parents(
                    tree, state, roots, dispatcher, turn_id, context, hook_scope,
                  )
                }
              }
            }
          }
          state = self.start_ready_children(
            tree, group, state, roots, context, dispatcher, turn_id, hook_scope,
          )
        }
        for effect in wave {
          let input = roots[effect.effect_id().to_int()]
          match
            self.fold_effect_input(
              state,
              input,
              dispatcher,
              context.run_id,
              turn_id,
              context.session_id,
              "sp_tool_tree_root",
              snap,
            ) {
            Return(result) => {
              returning.val = true
              returned.val = Some(StopWith(result))
              group.return_immediately()
              return
            }
            Continue(next) => state = next
          }
          self.fire_post_event_hooks(input, hook_scope)
        }
        returning.val = true
        returned.val = Some(ContinueWith(state))
        group.return_immediately()
      })
      match returned.val {
        Some(step) => step
        None =>
          raise EffectExecutionFailed(
            phase="tool group",
            cause="completed without a result",
          )
      }
    },
  ) catch {
    error => Err(tool_tree_error(error))
  }
  match attempted {
    Err(error) => {
      if tree.cleanup_error is Some(detail) {
        raise ExecutionCleanupFailed(primary=error, detail~)
      }
      raise error
    }
    Ok(step) =>
      if aborted.val {
        self.pump_abort(
          state,
          context,
          dispatcher,
          context.run_id,
          turn_id,
          context.session_id,
          on_cancel=reports => tree.record_cancellations(reports),
        )
      } else {
        step
      }
  }
}

///|
async fn Puppet::complete_child(
  self : Puppet,
  state : RunState,
  id : EffectId,
  call : ToolCall,
  outcome : @kernel.ToolOutcome,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  context : ExecutionContext,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  let input : RunInput = ToolCompleted(payload={
    effect_id: id,
    call_id: call.call_id,
    tool_name: call.name,
    arguments: call.arguments,
    outcome,
  })
  let output = reduce(state, context.catalog, input) catch {
    error =>
      raise ReducerInvariantViolation(
        category=IllegalPhase(phase="child rejection", detail=error.to_string()),
      )
  }
  self.commit_boundary(
    output.next_state(),
    ToolCommitted,
    output.events(),
    dispatcher,
    context.run_id,
    turn_id,
    context.session_id,
    "sp_child_rejected_" + id.to_int().to_string(),
  )
  self.fire_post_event_hooks(input, hook_scope)
  output.next_state()
}

///|
fn has_pending_child(state : RunState, parent_id : EffectId) -> Bool {
  state
  .pending_effects()
  .any(e => {
    e is ExecuteTool(payload=p, ..) &&
    p.parent is Some((pid, _, _)) &&
    pid == parent_id
  })
}

///|
async fn Puppet::commit_child_completion(
  self : Puppet,
  tree : ToolTree,
  state : RunState,
  effect_id : EffectId,
  input : RunInput,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  context : ExecutionContext,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  let output = reduce(state, context.catalog, input) catch {
    error =>
      raise ReducerInvariantViolation(
        category=IllegalPhase(
          phase="child completion",
          detail=error.to_string(),
        ),
      )
  }
  let next_state = output.next_state()
  self.commit_boundary(
    next_state,
    ToolCommitted,
    output.events(),
    dispatcher,
    context.run_id,
    turn_id,
    context.session_id,
    "sp_child_done_" + effect_id.to_int().to_string(),
  )
  self.fire_post_event_hooks(input, hook_scope)
  if next_state.phase() == Terminal {
    raise EffectExecutionFailed(
      phase="child completion",
      cause="child completion violated run invariants",
    )
  }
  // Return precisely the outcome committed by the reducer, including
  // its runtime failure classification, rather than reconstructing it.
  let mut completed : @kernel.ToolOutcome? = None
  for event in output.events() {
    if event is ToolCompleted(outcome~, ..) {
      completed = Some(outcome)
    }
  }
  guard completed is Some(outcome) else {
    raise EffectExecutionFailed(
      phase="child completion",
      cause="reducer did not settle the child",
    )
  }
  let reply = tree.child_replies[effect_id.to_int()]
  tree.child_replies.remove(effect_id.to_int())
  reply.finish(
    if outcome is NotExecuted(reason=Revoked, ..) {
      Interrupted(
        reason="tool version revoked before provider start",
        cancellation=AlreadySettled,
        side_effects_possible=false,
      )
    } else {
      Completed(outcome)
    },
  )
  next_state
}

///|
async fn Puppet::settle_abandoned_child(
  self : Puppet,
  tree : ToolTree,
  state : RunState,
  effect : Effect,
  revoked~ : Bool,
  explicit_reply~ : ChildReply?,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  context : ExecutionContext,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  guard effect is ExecuteTool(effect_id~, payload~) else {
    abort("abandoned non-tool child")
  }
  let id = effect_id.to_int()
  let call = payload.tool_call()
  let outcome : @kernel.ToolOutcome = if revoked {
    NotExecuted(reason=Revoked, original_call_id=call.call_id)
  } else {
    RuntimeFailure(
      error_category="Cancelled",
      message="parent tool settled before child started",
    )
  }
  let next_state = self.complete_child(
    state, effect_id, call, outcome, dispatcher, turn_id, context, hook_scope,
  )
  tree.waiting.remove(id)
  let reply = match explicit_reply {
    Some(r) => {
      tree.child_replies.remove(id)
      Some(r)
    }
    None => {
      let existing = tree.child_replies.get(id)
      tree.child_replies.remove(id)
      existing
    }
  }
  if reply is Some(r) {
    r.finish(
      Interrupted(
        reason=if revoked {
          "parent tool revoked before child start"
        } else {
          "parent tool has settled"
        },
        cancellation=AlreadySettled,
        side_effects_possible=false,
      ),
    )
  }
  next_state
}

///|
async fn Puppet::settle_waiting_children(
  self : Puppet,
  tree : ToolTree,
  state : RunState,
  parent_id : EffectId,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  context : ExecutionContext,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  let to_settle : Array[Effect] = []
  for _, effect in tree.waiting {
    if effect is ExecuteTool(payload~, ..) &&
      payload.parent is Some((pid, _, _)) &&
      pid == parent_id {
      to_settle.push(effect)
    }
  }
  let mut next_state = state
  let revoked = match context.revocations {
    Some(facts) => tree.is_revoked(parent_id, facts)
    None => false
  }
  for effect in to_settle {
    next_state = self.settle_abandoned_child(
      tree,
      next_state,
      effect,
      revoked~,
      explicit_reply=None,
      dispatcher,
      turn_id,
      context,
      hook_scope,
    )
  }
  next_state
}

///|
async fn Puppet::finalize_deferred_parents(
  self : Puppet,
  tree : ToolTree,
  state : RunState,
  roots : Map[Int32, RunInput],
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  context : ExecutionContext,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  let mut next_state = state
  while true {
    let mut ready_entry : (Int32, Effect, RunInput)? = None
    for id, entry in tree.deferred_completions {
      let (effect, input) = entry
      if !has_pending_child(next_state, effect.effect_id()) {
        ready_entry = Some((id, effect, input))
        break
      }
    }
    guard ready_entry is Some((id, effect, input)) else { break }
    tree.deferred_completions.remove(id)
    tree.running.remove(id)
    guard effect is ExecuteTool(effect_id~, payload~) else {
      abort("deferred non-tool completion")
    }
    if payload.parent is None {
      roots[id] = input
    } else {
      next_state = self.commit_child_completion(
        tree, next_state, effect_id, input, dispatcher, turn_id, context, hook_scope,
      )
    }
  }
  next_state
}
