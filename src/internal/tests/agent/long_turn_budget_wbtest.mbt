///|
/// Regression tests for legitimate long turns exceeding the old
/// `2 * max_tool_rounds + 1` pump iteration cap while kernel budgets remain the
/// sole semantic limit.

///|
async test "long_turn/mixed_pre_rejected_steps_and_tool_rounds_do_not_hit_pump_loop_exceeded" {
  let steps : Array[@test_support.ScriptedModelStep] = []
  // 40 unknown-tool calls (pre-rejected, no tool_rounds consumed) + 90 valid
  // tool rounds (130 model steps before final answer -> > 220 pump iterations
  // under the old `2 * 100 + 1 = 201` backstop).
  for i in 0..<40 {
    steps.push(
      Respond(
        @test_support.tk_tool_call_response(
          "missing_tool",
          "pre_rej_\{i}",
          Json::null(),
        ),
      ),
    )
  }
  for i in 0..<90 {
    steps.push(
      Respond(
        @test_support.tk_tool_call_response("probe", "ok_\{i}", Json::null()),
      ),
    )
  }
  steps.push(Respond(@test_support.tk_stop_response("done")))
  let model = @test_support.ScriptedModel(steps)
  let tools = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("probe", "")],
    Map::from_array([("probe", OutcomeOk(@test_support.tk_ok_result("ok")))]),
  )
  let store = @test_support.RecordingSessionPort()
  let observer = @test_support.RecordingObserver()
  let agent = Agent(
    events=EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", tools=[tools], sessions=[store], observers=[
        observer,
      ]),
    ],
    config=agent_config(max_tool_rounds=Some(100)),
  )
  let result = agent.run_turn(
    @test_support.tk_user_msg("long mixed turn"),
    "session_long_mixed",
  )
  guard result.message is AssistantMessage(content=[Text("done")], ..) else {
    fail("expected final assistant text 'done'")
  }
  assert_eq(model.call_count(), 131)
  assert_eq(tools.exec_records().length(), 90)
}

///|
async test "long_turn/max_tool_rounds_100_still_fires_tool_loop_exceeded_at_101" {
  let steps : Array[@test_support.ScriptedModelStep] = []
  for i in 0..<105 {
    steps.push(
      Respond(
        @test_support.tk_tool_call_response("probe", "round_\{i}", Json::null()),
      ),
    )
  }
  let model = @test_support.ScriptedModel(steps)
  let tools = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("probe", "")],
    Map::from_array([("probe", OutcomeOk(@test_support.tk_ok_result("ok")))]),
  )
  let store = @test_support.RecordingSessionPort()
  let observer = @test_support.RecordingObserver()
  let agent = Agent(
    events=EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", tools=[tools], sessions=[store], observers=[
        observer,
      ]),
    ],
    config=agent_config(max_tool_rounds=Some(100)),
  )
  match
    (Ok(
      agent.run_turn(
        @test_support.tk_user_msg("hit budget"),
        "session_budget_100",
      ),
    ) catch {
      e => Err(e)
    }) {
    Err(ToolLoopExceeded(consumed~, limit~)) => {
      assert_eq(consumed, 101)
      assert_eq(limit, 100)
    }
    _ => fail("expected ToolLoopExceeded(consumed=101, limit=100)")
  }
  assert_eq(tools.exec_records().length(), 100)
}
