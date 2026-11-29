///|
async test "delete_session/detaches_child_provenance_snapshot_and_clears_progress" {
  let store = @test_support.RecordingSessionPort()
  store.seed("parent", {
    messages: [
      @test_support.tk_user_msg("step 1"),
      AssistantMessage(
        content=[Text("reply 1")],
        tool_calls=[],
        reasoning=None,
        finish_reason=Stop,
      ),
      @test_support.tk_user_msg("step 2"),
    ],
    metadata: Map::from_array([("posoco.title", Json::string("parent title"))]),
  })
  let model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("child reply")),
    Respond(@test_support.tk_stop_response("reborn parent reply")),
  ])
  let agent = Agent(
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store]),
    ],
    config=agent_config(max_tool_rounds=Some(4)),
    events=EventSystem(),
  )
  let forked = agent.runtime.fork_session(
    "parent",
    new_session_id=Some("child"),
    at_message_index=Some(2),
  )
  assert_eq(forked.messages_after, 2)
  assert_true(agent.runtime.core_facts.has_session("parent"))
  assert_true(agent.runtime.core_facts.read_source("child") is Some(_))

  agent.runtime.delete_session("parent")

  assert_false(agent.runtime.core_facts.has_session("parent"))
  assert_false(agent.runtime.progress.tracked_sessions().contains("parent"))
  assert_false(store.store.contains("parent"))
  // Child provenance remains readable via detached source snapshot.
  match agent.runtime.core_facts.read_source("child") {
    Some(source_snap) => assert_eq(source_snap.messages.length(), 2)
    None => abort("expected detached source snapshot to survive parent delete")
  }
  ignore(agent.run_turn(@test_support.tk_user_msg("continue child"), "child"))
  // Re-using the deleted session id starts cleanly from scratch.
  ignore(agent.run_turn(@test_support.tk_user_msg("fresh start"), "parent"))
  let reborn = store.load("parent")
  assert_eq(reborn.messages.length(), 2)
}
