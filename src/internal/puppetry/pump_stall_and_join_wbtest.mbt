///|
/// Regression tests for parent-child tool tree lifecycle races:
/// - parent returns while child is waiting in admission (`before_tool`)
/// - parent returns while child is already executing (fails and cancels orphan)
/// - child scheduling encounters an already-settled parent scope

///|
priv struct BlockingChildHook {
  entered : @cond_var.Cond
  release : @cond_var.Cond
  entered_flag : Ref[Bool]
  release_flag : Ref[Bool]
  target : String
}

///|
impl @port.PipelineHook for BlockingChildHook with fn before_tool(
  self,
  call : @kernel.ToolCall,
) -> @port.ToolDecision {
  if call.name.to_string() == self.target {
    self.entered_flag.val = true
    self.entered.broadcast()
    while !self.release_flag.val {
      self.release.wait()
    }
  }
  Approve(call~)
}

///|
fn child_tree_catalog() -> @kernel_exec.ToolCatalogSnapshot raise CatalogCompositionError {
  let builder = ToolCatalogBuilder()
  for name in ["parent", "child"] {
    ignore(
      builder.add(
        @kernel.ToolDef(
          name=ToolName::unchecked(name),
          description=name,
          input_schema={},
          owner=OwnerId::unchecked(name),
          policy=Exclusive,
          provenance=None,
          exposure=if name == "child" { Deferred } else { Direct },
        ),
      ),
    )
  }
  builder.finish(version=CatalogVersion(1))
}

///|
async test "tool_tree/parent_returns_during_child_admission_settles_child_as_interrupted" {
  let hook_entered = @cond_var.Cond()
  let hook_release = @cond_var.Cond()
  let entered_flag = Ref(false)
  let release_flag = Ref(false)
  let child_executed = Ref(0)
  let child_reply : Array[@kernel.InvocationResult] = []
  let reply_ready = @cond_var.Cond()
  @async.with_timeout(3_000, async fn() {
    @async.with_task_group(group => {
      let host = JournalChildHost::{
        model: FixtureHost(
          [
            Ok(fixture_tool_calls([fixture_call("parent", "p1")])),
            Ok(fixture_stop("recovered")),
          ],
          Map::from_array([]),
        ),
        execute: async fn(_id, name, scope) {
          if name.to_string() == "child" {
            child_executed.val += 1
            return Success(content="should not run", structured=None)
          }
          group.spawn_bg(() => {
            child_reply.push((scope.invoke)("child", {}))
            reply_ready.broadcast()
          })
          while !entered_flag.val {
            hook_entered.wait()
          }
          // Return while the child is blocked inside `finalize_tool_call`.
          Success(content="parent exited early", structured=None)
        },
        cancel: ids => ids.map(id => (id, Stopped)),
      }
      let hook = BlockingChildHook::{
        entered: hook_entered,
        release: hook_release,
        entered_flag,
        release_flag,
        target: "child",
      }
      let config = canonical_puppet_config(
        host,
        child_tree_catalog(),
        InMemoryJournal(),
        [],
        [],
        None,
      )
      let puppet = Puppet({
        ..config,
        hooks: [hook as &@port.PipelineHook],
        tool_call_owners: Map::from_array([("parent", ["child"])]),
      })
      group.spawn_bg(async fn() {
        while !entered_flag.val {
          hook_entered.wait()
        }
        // Let the parent's `Finished` arrive and be processed first.
        @async.sleep(30)
        release_flag.val = true
        hook_release.broadcast()
      })
      match fixture_prompt(puppet, "admission_race") {
        Accepted(..) => ()
        other =>
          fail(
            "expected clean completion after admission race, got " +
            other.to_string(),
          )
      }
      while child_reply.is_empty() {
        reply_ready.wait()
      }
      assert_eq(child_executed.val, 0)
      guard child_reply
        is [
          Interrupted(
            cancellation=AlreadySettled,
            side_effects_possible=false,
            ..
          ),
        ] else {
        fail(
          "expected Interrupted(AlreadySettled, side_effects_possible=false)",
        )
      }
    })
  })
}

///|
async test "tool_tree/parent_returns_while_child_running_still_fails_and_cancels_orphan" {
  let child_started = @cond_var.Cond()
  let child_started_flag = Ref(false)
  let cancel_ids : Array[EffectId] = []
  let child_reply : Array[@kernel.InvocationResult] = []
  let reply_ready = @cond_var.Cond()
  @async.with_timeout(3_000, async fn() {
    @async.with_task_group(group => {
      let host = JournalChildHost::{
        model: FixtureHost(
          [Ok(fixture_tool_calls([fixture_call("parent", "p1")]))],
          Map::from_array([]),
        ),
        execute: async fn(_id, name, scope) {
          if name.to_string() == "child" {
            child_started_flag.val = true
            child_started.broadcast()
            let never = @cond_var.Cond()
            never.wait()
            return Success(content="unreachable", structured=None)
          }
          group.spawn_bg(() => {
            child_reply.push((scope.invoke)("child", {}))
            reply_ready.broadcast()
          })
          while !child_started_flag.val {
            child_started.wait()
          }
          // Returning while a child is actively executing violates structured
          // concurrency and must trigger cleanup instead of hanging forever.
          Success(content="parent exited before child", structured=None)
        },
        cancel: ids => {
          cancel_ids.append(ids)
          ids.map(id => (id, Stopped))
        },
      }
      let config = canonical_puppet_config(
        host,
        child_tree_catalog(),
        InMemoryJournal(),
        [],
        [],
        None,
      )
      let puppet = Puppet({
        ..config,
        tool_call_owners: Map::from_array([("parent", ["child"])]),
      })
      match fixture_prompt(puppet, "running_child_violation") {
        Rejected(error=EffectExecutionFailed(phase="tool completion", cause~)) =>
          assert_true(cause.contains("joining"))
        other =>
          fail(
            "expected EffectExecutionFailed for unjoined running child, got " +
            other.to_string(),
          )
      }
      assert_eq(cancel_ids.length(), 1)
      while child_reply.is_empty() {
        reply_ready.wait()
      }
      guard child_reply
        is [Interrupted(cancellation=Stopped, side_effects_possible=true, ..)] else {
        fail("expected orphan child waiter to receive Interrupted(Stopped)")
      }
    })
  })
}

///|
async test "tool_tree/start_ready_children_abandons_child_when_parent_scope_closed" {
  let catalog = child_tree_catalog()
  let host = FixtureHost([], Map::from_array([]))
  let journal = InMemoryJournal()
  let config = canonical_puppet_config(host, catalog, journal, [], [], None)
  let puppet = Puppet({
    ..config,
    tool_call_owners: Map::from_array([("parent", ["child"])]),
  })
  let run_id = @kernel.RunId::unchecked("run_child_wave_closed")
  let turn_id = @kernel.TurnId::unchecked("turn_child_wave_closed")
  let session_id = @kernel.SessionId::unchecked("sess_child_wave_closed")
  let init = RunState::initial(
    run_id~,
    session_id~,
    budget=Budget::default_run(),
  )
  let started = reduce(
    init,
    catalog,
    Start(payload={
      initial_messages: [@kernel.Message::UserMessage(content=[Text("go")])],
      catalog_version: catalog.version(),
    }),
  )
  let (model_state, _, _) = puppet.declare_model_effect_if_ready(
    started.next_state(),
    [],
    {},
    run_hooks=false,
  )
  let model_step = model_state.current_model_step_id()
  let awaiting = reduce(
    model_state,
    catalog,
    ModelCompleted(payload={
      effect_id: model_state.pending_effects()[0].effect_id(),
      model_step_id: model_step,
      processed_messages: [],
      completion: fixture_tool_calls([fixture_call("parent", "p1")]),
    }),
  )
  let parent_effect = awaiting.next_state().pending_effects()[0]
  let parent_id = parent_effect.effect_id()
  let (declared, child_effect, _) = @kernel_exec.declare_tool_child(
    awaiting.next_state(),
    catalog,
    parent_id,
    ToolName::unchecked("child"),
    {},
    ["child"],
    None,
  )
  let child_id = child_effect.effect_id()
  let reply = ChildReply::{
    ready: @cond_var.Cond(),
    result: None,
    effect_id: Some(child_id),
    started: false,
  }
  let tree = ToolTree::{
    queue: @aqueue.Queue(kind=Unbounded),
    active: Ref(true),
    scopes: Map::from_array([(parent_id.to_int(), Ref(false))]),
    replies: [reply],
    child_replies: Map::from_array([(child_id.to_int(), reply)]),
    waiting: Map::from_array([(child_id.to_int(), child_effect)]),
    running: Map::from_array([(parent_id.to_int(), parent_effect)]),
    executing: Map::from_array([]),
    cancellations: Map::from_array([(parent_id.to_int(), AlreadySettled)]),
    deferred_completions: Map::from_array([
      (
        parent_id.to_int(),
        (
          parent_effect,
          ToolCompleted(payload={
            effect_id: parent_id,
            call_id: CallId::unchecked("p1"),
            tool_name: ToolName::unchecked("parent"),
            arguments: {},
            outcome: Success(content="parent done", structured=None),
          }),
        ),
      ),
    ]),
    cleanup_error: None,
  }
  let roots : Map[Int32, RunInput] = Map::from_array([])
  let dispatcher = EventDispatcher(run_id, turn_id, session_id)
  let context = ExecutionContext(
    host,
    catalog~,
    run_id~,
    session_id~,
    mailbox=puppet.mailbox,
  )
  let hook_scope : @types.EventScope = { session_id, run_id, turn_id, }
  @async.with_task_group(group => {
    let next_state = puppet.start_ready_children(
      tree,
      group,
      declared.next_state(),
      roots,
      context,
      dispatcher,
      turn_id,
      hook_scope,
    )
    assert_true(tree.waiting.is_empty())
    assert_true(tree.child_replies.is_empty())
    assert_true(tree.deferred_completions.is_empty())
    assert_true(roots.contains(parent_id.to_int()))
    assert_eq(next_state.pending_effects().length(), 1)
    guard reply.result
      is Some(
        Interrupted(
          cancellation=AlreadySettled,
          side_effects_possible=false,
          ..
        ),
      ) else {
      fail("expected abandoned waiting child reply to be Interrupted")
    }
  })
}
