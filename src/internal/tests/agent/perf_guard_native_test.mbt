///|
/// Permanent wall-clock tripwires for the ultraspeed performance fixes.
/// Native-only so @async.now() is meaningful; thresholds are generous
/// (~100x over observed post-fix costs) to keep CI stable.

///|
/// StreamAccumulator text path: 100k × 4-char TextDelta pushes must complete
/// in well under 2s. Catches an O(L²) recurrence where repeated string
/// concatenation copied the whole prefix on every push.
#cfg(target="native")
async test "perf guard: stream accumulator text push is sub-quadratic" {
  let n = 100_000
  let acc = @types.StreamAccumulator()
  let t0 = @async.now()
  for _i in 0..<n {
    acc.push(TextDelta(token="abcd"))
  }
  let dt = @async.now() - t0
  assert_true(
    dt < 2000,
    msg="100k TextDelta pushes took " + dt.to_string() + "ms, expected < 2000ms",
  )
  assert_eq(acc.text().length(), n * 4)
}

///|
/// Reducer wave commit path: 8 waves × 4 parallel tools over a growing
/// transcript must complete in a few seconds. Catches an O(K·N) rebuild
/// recurrence where each tool result triggered a full transcript copy.
#cfg(target="native")
async test "perf guard: multi-wave tool commit is linear in transcript" {
  let waves = 8
  let tools_per_wave = 4
  let steps : Array[@test_support.ScriptedModelStep] = []
  for wave in 0..<waves {
    let calls : Array[@kernel.ToolCall] = []
    for i in 0..<tools_per_wave {
      let id = "w" + wave.to_string() + "_t" + i.to_string()
      calls.push({
        call_id: @kernel.CallId::unchecked(id),
        name: @kernel.ToolName::unchecked("echo"),
        arguments: Json::object(Map::from_array([])),
      })
    }
    let completion : @kernel.Completion = Completion(
      content=[],
      tool_calls=calls,
      reasoning=None,
      finish_reason=ToolCalls,
      usage=None,
    )
    steps.push(
      @test_support.ScriptedModelStep::Respond({
        completion,
        processed_messages: [],
      }),
    )
  }
  steps.push(
    @test_support.ScriptedModelStep::Respond(
      @test_support.tk_stop_response("done"),
    ),
  )

  let outcomes : Map[String, @test_support.ScriptedToolOutcome] = Map::from_array([],
  )
  outcomes["echo"] = @test_support.ScriptedToolOutcome::OutcomeOk(
    @test_support.tk_ok_result("ok"),
  )
  let provider = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("echo", "echo tool")],
    outcomes,
  )
  let store = @test_support.RecordingSessionPort()
  let config : @posoco.AgentConfig = @posoco.agent_config(
    max_tool_rounds=Some(waves + 2),
  )
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(
        id="model",
        model=Some(@test_support.ScriptedModel(steps)),
      ),
      @test_support.tk_ext(id="io", tools=[provider], sessions=[store]),
    ],
    config~,
  )

  let t0 = @async.now()
  let result = agent.run_turn(@test_support.tk_user_msg("go"), "perf_wave")
  let dt = @async.now() - t0
  ignore(result)
  assert_true(
    dt < 5000,
    msg="8 waves x 4 tools took " + dt.to_string() + "ms, expected < 5000ms",
  )
}

///|
/// Streaming turn: 50k chunks through a @test_support.ScriptedModel+@test_support.RecordingObserver agent
/// turn must complete < 5s. Catches accidental synchronous fan-out or
/// per-chunk persistence recurrence. Telemetry is intentionally lossy under
/// overload; this guard checks wall time, not event counts.
#cfg(target="native")
async test "perf guard: streaming turn drains 50k chunks fast" {
  let n = 50_000
  let chunks : Array[@types.StreamChunk] = []
  for _i in 0..<n {
    chunks.push(TextDelta(token="abcd"))
  }
  let model = @test_support.ScriptedModel([
    @test_support.ScriptedModelStep::Stream(
      chunks~,
      response=@test_support.tk_stop_response("ok"),
    ),
  ])
  let store = @test_support.RecordingSessionPort()
  let observer = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[observer]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(10)),
  )

  let t0 = @async.now()
  let result = agent.run_turn(@test_support.tk_user_msg("hello"), "s2")
  let dt = @async.now() - t0
  ignore(result)
  assert_true(
    dt < 5000,
    msg="50k chunk streaming turn took " +
      dt.to_string() +
      "ms, expected < 5000ms",
  )
}

///|
/// High-fanout structured-JSON wave commit path: 40 waves × 16 parallel tools
/// carrying 20-field JSON arguments and structured outcomes must complete in
/// well under 1.5s (observed ~44ms post-fix vs ~2858ms pre-fix; 80×16 scales
/// linearly at ~85ms vs >11400ms pre-fix, >100x faster).
#cfg(target="native")
async test "perf guard: high-fanout structured JSON waves stay linear" {
  let waves = 40
  let tools_per_wave = 16
  let payload_fields : Map[String, Json] = Map::from_array([])
  for k in 0..<20 {
    payload_fields["field_" + k.to_string()] = Json::string(
      "value_payload_data_" + k.to_string(),
    )
  }
  let arg_json = Json::object(payload_fields)
  let steps : Array[@test_support.ScriptedModelStep] = []
  for wave in 0..<waves {
    let calls : Array[@kernel.ToolCall] = []
    for i in 0..<tools_per_wave {
      let id = "w" + wave.to_string() + "_t" + i.to_string()
      calls.push({
        call_id: @kernel.CallId::unchecked(id),
        name: @kernel.ToolName::unchecked("echo"),
        arguments: arg_json,
      })
    }
    let completion : @kernel.Completion = Completion(
      content=[],
      tool_calls=calls,
      reasoning=None,
      finish_reason=ToolCalls,
      usage=None,
    )
    steps.push(
      @test_support.ScriptedModelStep::Respond({
        completion,
        processed_messages: [],
      }),
    )
  }
  steps.push(
    @test_support.ScriptedModelStep::Respond(
      @test_support.tk_stop_response("done"),
    ),
  )

  let outcomes : Map[String, @test_support.ScriptedToolOutcome] = Map::from_array([],
  )
  outcomes["echo"] = @test_support.ScriptedToolOutcome::OutcomeOk(
    @kernel.ToolOutcome::Success(content="ok", structured=Some(arg_json)),
  )
  let provider = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("echo", "echo tool")],
    outcomes,
  )
  let store = @test_support.RecordingSessionPort()
  let config : @posoco.AgentConfig = @posoco.agent_config(
    max_tool_rounds=Some(waves + 2),
  )
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(
        id="model",
        model=Some(@test_support.ScriptedModel(steps)),
      ),
      @test_support.tk_ext(id="io", tools=[provider], sessions=[store]),
    ],
    config~,
  )

  let t0 = @async.now()
  let result = agent.run_turn(
    @test_support.tk_user_msg("go"),
    "perf_wave_heavy",
  )
  let dt = @async.now() - t0
  ignore(result)
  assert_true(
    dt < 1500,
    msg="40 waves x 16 structured tools took " +
      dt.to_string() +
      "ms, expected < 1500ms",
  )
}
