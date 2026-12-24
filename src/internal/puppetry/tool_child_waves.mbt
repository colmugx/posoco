///|
async fn Puppet::start_ready_children(
  self : Puppet,
  tree : ToolTree,
  group : @async.TaskGroup,
  state : RunState,
  roots : Map[Int32, RunInput],
  context : ExecutionContext,
  dispatcher : EventDispatcher,
  turn_id : TurnId,
  hook_scope : @types.EventScope,
) -> RunState raise PuppetError {
  let mut next_state = state
  let parents : Map[Int32, EffectId] = Map::from_array([])
  for _, effect in tree.waiting {
    if effect is ExecuteTool(payload~, ..) &&
      payload.parent is Some((parent, _, _)) {
      parents[parent.to_int()] = parent
    }
  }
  for _, parent in parents {
    let siblings : Array[Effect] = []
    for _, effect in tree.running {
      if effect is ExecuteTool(payload~, ..) &&
        payload.parent is Some((p, _, _)) &&
        p == parent {
        siblings.push(effect)
      }
    }
    for _, effect in tree.waiting {
      if effect is ExecuteTool(payload~, ..) &&
        payload.parent is Some((p, _, _)) &&
        p == parent {
        siblings.push(effect)
      }
    }
    let first = scheduled_tool_effect_waves(
        siblings,
        context.catalog,
        next_state.catalog_version(),
      )[0]
    let ready = first.filter(effect => {
      tree.waiting.contains(effect.effect_id().to_int())
    })
    if ready.is_empty() {
      continue
    }
    let parent_revoked = match context.revocations {
      Some(facts) => tree.is_revoked(parent, facts)
      None => false
    }
    if !(tree.scopes.get(parent.to_int()) is Some({ val: true, })) ||
      parent_revoked {
      for effect in ready {
        next_state = self.settle_abandoned_child(
          tree,
          next_state,
          effect,
          revoked=parent_revoked,
          explicit_reply=None,
          dispatcher,
          turn_id,
          context,
          hook_scope,
        )
      }
      next_state = self.finalize_deferred_parents(
        tree, next_state, roots, dispatcher, turn_id, context, hook_scope,
      )
      continue
    }
    let calls : Array[ToolCall] = []
    let mut model_step : @kernel_exec.ModelStepId? = None
    for effect in ready {
      guard effect is ExecuteTool(payload~, ..) else {
        abort("scheduled non-tool child")
      }
      calls.push(payload.tool_call())
      model_step = Some(payload.model_step_id)
    }
    self.commit_boundary(
      next_state,
      ToolCommitted,
      [ToolWaveStarted(model_step_id=model_step.unwrap(), calls~)],
      dispatcher,
      context.run_id,
      turn_id,
      context.session_id,
      "sp_child_wave_" + ready[0].effect_id().to_int().to_string(),
    )
    // The journal may suspend. A parent which returned meanwhile must not
    // start its child, even if the child was already admitted and approved.
    let parent_revoked_after = match context.revocations {
      Some(facts) => tree.is_revoked(parent, facts)
      None => false
    }
    if !(tree.scopes.get(parent.to_int()) is Some({ val: true, })) ||
      parent_revoked_after {
      for effect in ready {
        next_state = self.settle_abandoned_child(
          tree,
          next_state,
          effect,
          revoked=parent_revoked_after,
          explicit_reply=None,
          dispatcher,
          turn_id,
          context,
          hook_scope,
        )
      }
      next_state = self.finalize_deferred_parents(
        tree, next_state, roots, dispatcher, turn_id, context, hook_scope,
      )
      continue
    }
    for effect in ready {
      let id = effect.effect_id().to_int()
      tree.waiting.remove(id)
      tree.launch(group, effect, context, self.config.tool_call_owners)
    }
  }
  next_state
}
