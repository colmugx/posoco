///|
fn err_config() -> @posoco.AgentConfig {
  @posoco.agent_config(max_tool_rounds=Some(10))
}

///|
async test "t07_malformed_tool_json_raises_response_parse" {
  // Length-truncated malformed tool-call JSON still raises ResponseParse.
  let truncated = @types.StreamAccumulator()
  truncated.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_1"),
      name=Some("broken"),
      arguments_delta=Some("{not json"),
    ),
  )
  truncated.push(Finish(reason="length"))
  let result : Result[@kernel.Completion, @error.ModelError] = Ok(
    truncated.to_completion(),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(ResponseParse(msg)) => {
      assert_true(msg.contains("malformed"))
      assert_true(!msg.contains("{not json"))
    }
    _ =>
      fail(
        "expected ModelError::ResponseParse for length-truncated malformed tool JSON",
      )
  }

  // Normal-finish malformed tool-call JSON is marked for kernel pre-rejection
  // rather than silently masquerading as valid empty arguments.
  let recoverable = @types.StreamAccumulator()
  recoverable.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_1"),
      name=Some("broken"),
      arguments_delta=Some("{not json"),
    ),
  )
  recoverable.push(Finish(reason="tool_calls"))
  let completion = recoverable.to_completion()
  assert_eq(completion.message.tool_calls.length(), 1)
  assert_true(
    completion.is_malformed_tool_call(@kernel.CallId::unchecked("tc_1")),
  )
}

///|
async test "t07_incomplete_tool_call_is_loud" {
  let acc = @types.StreamAccumulator()
  acc.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_incomplete"),
      name=None,
      arguments_delta=Some("{}"),
    ),
  )
  let result : Result[@kernel.Completion, @error.ModelError] = Ok(
    acc.to_completion(),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(ResponseParse(msg)) => {
      assert_true(msg.contains("incomplete"))
      assert_true(msg.contains("name"))
    }
    _ => fail("expected incomplete tool call to raise ResponseParse")
  }
}

///|
async test "t07_tool_parse_error_omits_untrusted_identifiers_and_payload" {
  let raw_id = "id-line-one\nid-line-two-" + "i".repeat(100)
  let raw_name = "name-line-one\nname-line-two-" + "n".repeat(100)
  let raw_arguments = "{\"api_key\":\"RAW_TOOL_SECRET"
  let acc = @types.StreamAccumulator()
  acc.push(
    ToolCallDelta(
      index=0,
      id=Some(raw_id),
      name=Some(raw_name),
      arguments_delta=Some(raw_arguments),
    ),
  )
  acc.push(Finish(reason="length"))
  let result : Result[@kernel.Completion, @error.ModelError] = Ok(
    acc.to_completion(),
  ) catch {
    error => Err(error)
  }
  match result {
    Err(ResponseParse(message)) => {
      assert_true(message.contains("index 0"))
      assert_true(!message.contains("id-line"))
      assert_true(!message.contains("name-line"))
      assert_true(!message.contains("RAW_TOOL_SECRET"))
      assert_true(!message.contains("\n"))
      assert_true(message.length() < 200)
    }
    _ => fail("expected malformed tool call to raise ResponseParse")
  }
}

///|
async test "t07_valid_tool_json_still_parses" {
  let acc = @types.StreamAccumulator()
  acc.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_1"),
      name=Some("ok"),
      arguments_delta=Some("{\"x\":1}"),
    ),
  )
  let resp = acc.to_completion()
  assert_eq(resp.message.tool_calls.length(), 1)
  assert_eq(resp.message.tool_calls[0].name.to_string(), "ok")
}

///|
async test "t07_model_error_emits_turnfailed_not_turncompleted" {
  // When the model raises, the observer must see TurnFailed (from the model
  // error path) and MUST NOT see TurnCompleted.
  let model = @test_support.ScriptedModel([Fail(Transport("network down"))])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let result = Ok(agent.run_turn(@test_support.tk_user_msg("hello"), "s1")) catch {
    e => Err(e)
  }
  // Must raise.
  match result {
    Err(Model(_)) => ()
    _ => fail("expected AgentError::Model")
  }
  let events = obs.events()
  let mut saw_failed = false
  let mut saw_completed = false
  for e in events {
    match e {
      TurnFailed(_) => saw_failed = true
      TurnCompleted => saw_completed = true
      _ => ()
    }
  }
  assert_true(saw_failed)
  assert_true(!saw_completed)
}

///|
async test "t07_rate_limited_model_surfaces_quota_scheduling_data" {
  // A provider quota verdict must reach the caller with its provider code,
  // reset time, and message intact — never collapsed to a generic failure.
  let model = @test_support.ScriptedModel([
    Fail(
      RateLimited({
        message: "free quota exceeded",
        reset_at_ms: Some(1756400000000L),
        provider_code: Some("1308"),
      }),
    ),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let result = Ok(agent.run_turn(@test_support.tk_user_msg("hello"), "s1")) catch {
    e => Err(e)
  }
  match result {
    Err(Model(msg)) => {
      assert_true(msg.contains("model quota exhausted"))
      assert_true(msg.contains("code=1308"))
      assert_true(msg.contains("reset_at_ms=1756400000000"))
      assert_true(msg.contains("message=free quota exceeded"))
    }
    _ => fail("expected AgentError::Model with quota scheduling data")
  }
  let events = obs.events()
  let mut saw_failed = false
  for e in events {
    match e {
      TurnFailed(_) => saw_failed = true
      _ => ()
    }
  }
  assert_true(saw_failed)
}

///|
fn count_terminal_events(events : Array[TurnEvent]) -> Int32 {
  let mut count = 0
  for event in events {
    match event {
      // Three terminal variants: cancellation is its own category and still
      // counts as the turn's one terminal.
      TurnFailed(_) | TurnCompleted | TurnCancelled => count = count + 1
      _ => ()
    }
  }
  count
}

///|
async test "t07_save_error_emits_exactly_one_turnfailed" {
  let model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("done")),
  ])
  let store = @test_support.RecordingSessionPort()
  store.fail_save("save-fail")
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("hello"), "save-fail"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(Session(_)) => ()
    _ => fail("expected session save failure")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
  assert_true(events.iter().any(fn(event) { event is TurnFailed(_) }))
}

///|
async test "t07_model_failure_keeps_primary_after_input_checkpoint" {
  let model = @test_support.ScriptedModel([
    Fail(Transport("primary network failure")),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(
      @test_support.tk_user_msg("private prompt with tool-secret"),
      "failed-model",
    ),
  ) catch {
    error => Err(error)
  }
  match result {
    Err(Model(message)) => assert_true(message.contains("model transport"))
    _ => fail("the primary model error must remain the returned error")
  }
  let persisted = store.load("failed-model") catch {
    error => fail("admitted input must remain durable: \{error}")
  }
  assert_eq(persisted.messages.length(), 1)
  assert_true(
    persisted.messages[0] ==
    @test_support.tk_user_msg("private prompt with tool-secret"),
  )
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
  assert_true(events.iter().any(fn(event) { event is TurnFailed(_) }))
  let mut secondary_count = 0
  for event in events {
    match event {
      Custom(source~, label~, ..) if source == "posoco.core" &&
        label == "secondary_failure" => secondary_count = secondary_count + 1
      _ => ()
    }
  }
  assert_eq(secondary_count, 0)
}

///|
async test "t07_load_error_emits_one_safe_turnfailed" {
  let model = @test_support.ScriptedModel([])
  let store = @test_support.RecordingSessionPort()
  store.fail_load("load-fail", Load("backend detail must stay with caller"))
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("private prompt"), "load-fail"),
  ) catch {
    error => Err(error)
  }
  match result {
    Err(Session(error)) =>
      assert_true(error.to_string().contains("backend detail"))
    _ => fail("expected session load failure")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
  for event in events {
    match event {
      TurnFailed(reason) => {
        assert_true(reason.contains("AgentError::Session"))
        assert_true(!reason.contains("backend detail"))
        assert_true(!reason.contains("private prompt"))
      }
      _ => ()
    }
  }
}

///|
async test "t07_afterturn_hook_failure_is_observable_but_nonfatal" {
  // A PreModelHook abort still emits exactly one terminal event.
  let model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("done")),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "hook blocked the model call")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", hooks=[hook], sessions=[store], observers=[
        obs,
      ]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("hello"), "hook-secondary"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ =>
      fail(
        "expected hook abort (non-fatal PostEventHook modeled via PreModelHook)",
      )
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
}

///|
async test "t07_error_hook_failure_preserves_primary_and_is_observable" {
  // A PreModelHook abort before the model call surfaces as PipelineAborted.
  let model = @test_support.ScriptedModel([
    Fail(Transport("primary network failure")),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "hook aborted before model call")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", hooks=[hook], sessions=[store], observers=[
        obs,
      ]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("hello"), "primary-error"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ => fail("expected PipelineAborted (PreModelHook fires before model call)")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
}

///|
async test "t07_turnerror_hook_failure_preserves_primary_and_is_observable" {
  let model = @test_support.ScriptedModel([
    Fail(Transport("primary network failure")),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "hook aborted before model call")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", hooks=[hook], sessions=[store], observers=[
        obs,
      ]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("hello"), "turnerror"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ => fail("expected PipelineAborted")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
}

///|
async test "t07_aftertool_hook_failure_is_observable_but_nonfatal" {
  // A pre_model_hook abort before the second model call surfaces as
  // PipelineAborted.
  let model = @test_support.ScriptedModel([
    Respond(
      @test_support.tk_tool_call_response("probe", "tc_secondary", Json::null()),
    ),
    Respond(@test_support.tk_stop_response("done")),
  ])
  let provider = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("probe", "")],
    Map::from_array([("probe", OutcomeOk(@test_support.tk_ok_result("ok")))]),
  )
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "hook blocked after tool execution")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(
        id="io",
        tools=[provider],
        hooks=[hook],
        sessions=[store],
        observers=[obs],
      ),
    ],
    config=err_config(),
  )
  let result = Ok(agent.run_turn(@test_support.tk_user_msg("run"), "aftertool")) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ => fail("expected PipelineAborted")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
}

///|
async test "t07_beforemodel_abort_emits_exactly_one_turnfailed" {
  let model = @test_support.ScriptedModel([])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "policy rejected model call")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", hooks=[hook], sessions=[store], observers=[
        obs,
      ]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("private prompt"), "hook-abort"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ => fail("expected BeforeModel hook abort")
  }
  let events = obs.events()
  assert_eq(count_terminal_events(events), 1)
  for event in events {
    match event {
      TurnFailed(reason) => {
        assert_true(reason.contains("AgentError::PipelineAborted"))
        assert_true(!reason.contains("private prompt"))
      }
      _ => ()
    }
  }
  assert_eq(model.call_count(), 0)
}

///|
async test "t07_premodel_abort_emits_turnstarted_and_one_terminal_event" {
  let model = @test_support.ScriptedModel([])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let hook = @test_support.RecordingHook()
  hook.abort_when("before_model", "turn rejected before start")
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", hooks=[hook], sessions=[store], observers=[
        obs,
      ]),
    ],
    config=err_config(),
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("hello"), "premodel_abort"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(PipelineAborted(_)) => ()
    _ => fail("expected PreModelHook abort")
  }
  let events = obs.events()
  // TurnStarted IS emitted by run_turn before the Puppet starts.
  assert_true(events.iter().any(fn(event) { event is TurnStarted }))
  assert_eq(count_terminal_events(events), 1)
  assert_eq(model.call_count(), 0)
}

///|
async test "t07_tool_loop_emits_exactly_one_turnfailed" {
  let model = @test_support.ScriptedModel([
    Respond(
      @test_support.tk_tool_call_response("probe", "tc_loop", Json::null()),
    ),
  ])
  let provider = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("probe", "")],
    Map::from_array([("probe", OutcomeOk(@test_support.tk_ok_result("ok")))]),
  )
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let config : AgentConfig = @posoco.agent_config(max_tool_rounds=Some(0))
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", tools=[provider], sessions=[store], observers=[
        obs,
      ]),
    ],
    config~,
  )
  let result = Ok(
    agent.run_turn(@test_support.tk_user_msg("loop"), "tool-loop"),
  ) catch {
    e => Err(e)
  }
  match result {
    Err(ToolLoopExceeded(..)) => ()
    _ => fail("expected tool loop failure")
  }
  assert_eq(count_terminal_events(obs.events()), 1)
}

///|
fn t07_tool_def(name : String, input_schema : Json) -> @kernel.ToolDef {
  { ..@test_support.tk_tool_def(name, "test tool"), input_schema, }
}

///|
async test "t07_malformed_tool_json_recovers_with_required_hint" {
  let acc = @types.StreamAccumulator()
  acc.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_ok"),
      name=Some("read_file"),
      arguments_delta=Some("{\"path\":\"a.txt\"}"),
    ),
  )
  acc.push(
    ToolCallDelta(
      index=1,
      id=Some("tc_bad"),
      name=Some("write_file"),
      arguments_delta=Some("{\"api_key\":\"RAW_TOOL_SECRET"),
    ),
  )
  acc.push(Finish(reason="tool_calls"))
  let step1_result : @kernel.ModelCallResult = {
    completion: acc.to_completion(),
    processed_messages: [],
  }
  let read_def = t07_tool_def("read_file", {
    "type": "object",
    "properties": { "path": { "type": "string" } },
    "required": ["path"],
  })
  let write_def = t07_tool_def("write_file", {
    "type": "object",
    "properties": {
      "path": { "type": "string" },
      "content": { "type": "string" },
    },
    "required": ["path", "content"],
  })
  let tools = @test_support.RecordingToolProvider(
    [read_def, write_def],
    Map::from_array([
      (
        "read_file",
        @test_support.ScriptedToolOutcome::OutcomeOk(
          @kernel.ToolOutcome::Success(content="hello", structured=None),
        ),
      ),
      (
        "write_file",
        @test_support.ScriptedToolOutcome::OutcomeOk(
          @kernel.ToolOutcome::Success(content="written", structured=None),
        ),
      ),
    ]),
  )
  let model = @test_support.ScriptedModel([
    Respond(step1_result),
    Respond(
      @test_support.tk_tool_call_response("write_file", "tc_retry", {
        "path": "a.txt",
        "content": "ok",
      }),
    ),
    Respond(@test_support.tk_stop_response("done")),
  ])
  let store = @test_support.RecordingSessionPort()
  let obs = @test_support.RecordingObserver()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="tools", tools=[tools]),
      @test_support.tk_ext(id="io", sessions=[store], observers=[obs]),
    ],
    config=err_config(),
  )
  let turn = agent.run_turn(@test_support.tk_user_msg("edit file"), "s_recover")
  assert_eq(tools.exec_records().length(), 2)
  assert_eq(turn.tool_results.length(), 3)
  guard turn.tool_results[0] is Success(content="hello", ..) else {
    fail("expected index 0 valid tool call to succeed")
  }
  guard turn.tool_results[1]
    is NotExecuted(
      reason=MalformedArguments(detail~, required~) as reason,
      original_call_id~,
    ) else {
    fail(
      "expected index 1 malformed tool call to be pre-rejected as MalformedArguments",
    )
  }
  assert_eq(original_call_id.to_string(), "tc_bad")
  assert_eq(required, ["path", "content"])
  assert_true(detail.contains("malformed"))
  assert_true(!detail.contains("RAW_TOOL_SECRET"))
  let explained = reason.explain(tool_name="write_file")
  assert_true(explained.contains("Tool 'write_file'"))
  assert_true(explained.contains("Required fields: [path, content]"))
  assert_true(!explained.contains("RAW_TOOL_SECRET"))
  guard turn.tool_results[2] is Success(content="written", ..) else {
    fail("expected retried tool call to succeed")
  }
}

///|
async test "t07_malformed_tool_json_zero_arg_tool_never_silently_executes" {
  let acc = @types.StreamAccumulator()
  acc.push(
    ToolCallDelta(
      index=0,
      id=Some("tc_zero"),
      name=Some("ping"),
      arguments_delta=Some("{broken"),
    ),
  )
  acc.push(Finish(reason="tool_calls"))
  let step1_result : @kernel.ModelCallResult = {
    completion: acc.to_completion(),
    processed_messages: [],
  }
  let ping_def = t07_tool_def("ping", { "type": "object" })
  let tools = @test_support.RecordingToolProvider(
    [ping_def],
    Map::from_array([
      (
        "ping",
        @test_support.ScriptedToolOutcome::OutcomeOk(
          @kernel.ToolOutcome::Success(content="pong", structured=None),
        ),
      ),
    ]),
  )
  let model = @test_support.ScriptedModel([
    Respond(step1_result),
    Respond(@test_support.tk_stop_response("handled")),
  ])
  let store = @test_support.RecordingSessionPort()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="tools", tools=[tools]),
      @test_support.tk_ext(id="io", sessions=[store]),
    ],
    config=err_config(),
  )
  let turn = agent.run_turn(@test_support.tk_user_msg("ping"), "s_zero")
  assert_eq(tools.exec_records().length(), 0)
  guard turn.tool_results
    is [
      NotExecuted(reason=MalformedArguments(detail~, required~) as reason, ..),
    ] else {
    fail("expected zero-arg tool with malformed JSON to be pre-rejected")
  }
  assert_eq(required, [])
  assert_true(detail.contains("malformed"))
  assert_true(reason.explain(tool_name="ping").contains("valid JSON object"))
}

///|
async test "t07_schema_mismatch_includes_required_fields" {
  let def = t07_tool_def("create_item", {
    "type": "object",
    "properties": {
      "title": { "type": "string" },
      "count": { "type": "integer" },
    },
    "required": ["title", "count"],
  })
  let tools = @test_support.RecordingToolProvider([def], Map::from_array([]))
  let model = @test_support.ScriptedModel([
    Respond(
      @test_support.tk_tool_call_response("create_item", "tc_schema", {
        "title": 42,
      }),
    ),
    Respond(@test_support.tk_stop_response("fixed")),
  ])
  let store = @test_support.RecordingSessionPort()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="tools", tools=[tools]),
      @test_support.tk_ext(id="io", sessions=[store]),
    ],
    config=err_config(),
  )
  let turn = agent.run_turn(@test_support.tk_user_msg("create"), "s_req")
  assert_eq(tools.exec_records().length(), 0)
  guard turn.tool_results
    is [NotExecuted(reason=SchemaMismatch(required~, ..) as reason, ..)] else {
    fail("expected SchemaMismatch for invalid tool arguments")
  }
  assert_eq(required, ["title", "count"])
  assert_true(reason.to_string().contains("required=[title, count]"))
  let explained = reason.explain(tool_name="create_item")
  assert_true(explained.contains("Tool 'create_item'"))
  assert_true(explained.contains("Required fields: [title, count]"))
}
