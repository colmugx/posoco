///|
priv struct LeakySearchStore {
  fail_mode : Bool
}

///|
impl @port.SessionPort for LeakySearchStore with fn load(self, id : String) -> @types.Session raise @error.SessionError {
  if self.fail_mode {
    raise Load("disk failure on \{id}")
  }
  {
    messages: [
      UserMessage(content=[Text("m0")]),
      UserMessage(content=[Text("m1")]),
    ],
    metadata: Map::from_array([]),
  }
}

///|
impl @port.SessionPort for LeakySearchStore with fn save(
  _self,
  _id : String,
  _session : @types.Session,
) -> Unit raise @error.SessionError {
  ()
}

///|
impl @port.SessionPort for LeakySearchStore with fn supports_search(_self) -> Bool {
  true
}

///|
impl @port.SessionPort for LeakySearchStore with fn search(
  self,
  query~ : String,
  exclude_session_id? : String,
  top_k? : Int32,
) -> Array[@port.SessionSearchHit] raise @error.SessionError {
  ignore(query)
  ignore(exclude_session_id)
  ignore(top_k)
  if self.fail_mode {
    raise Load("fts index corrupted")
  }
  // Deliberately ignores exclude_session_id to verify provider-level defense.
  [
    { session_id: "active-s", message_index: 0, snippet: "self leak", },
    { session_id: "other-s", message_index: 1, snippet: "  clean hit  ", },
  ]
}

///|
fn make_ctx(
  tool : String,
  args : Json,
  session_id~ : String = "active-s",
) -> @port.ToolCallContext {
  @port.ToolCallContext(
    effect_id=@kernel.EffectId::first(),
    call_id=@kernel.CallId::unchecked("c1"),
    name=@kernel.ToolName::unchecked(tool),
    arguments=args,
    register_cancel=fn(_) { () },
    scope={
      session_id: @kernel.SessionId::unchecked(session_id),
      run_id: @kernel.RunId::unchecked("r1"),
      effect_id: None,
      pressure: None,
    },
  )
}

///|
async test "session_recall_unit/defends_active_leak_validates_args_and_reports_failures" {
  let failures : Array[String] = []
  let store = LeakySearchStore::{ fail_mode: false, }
  let provider = SessionToolProvider(store~, read_hydrated=fn(_) { None }, on_failure=fn(
    msg,
  ) {
    failures.push(msg)
  })

  // Defensive filter strips active-s even when backend forgot exclude_session_id.
  let search_ok = provider.execute(
    make_ctx(
      "session_search",
      Json::object(Map::from_array([("query", Json::string("hit"))])),
    ),
  )
  match search_ok {
    Success(content~, ..) => {
      assert_false(content.contains("active-s"))
      assert_true(
        content.contains(
          "[1] session_id=\"other-s\" message_index=1\nclean hit",
        ),
      )
    }
    _ => abort("expected search success")
  }

  // Argument validation errors.
  for
    bad_args in [
      Json::string("not-object"),
      Json::object(Map::from_array([("query", Json::string("   "))])),
      Json::object(
        Map::from_array([
          ("query", Json::string("ok")),
          ("top_k", Json::number(0.0)),
        ]),
      ),
      Json::object(
        Map::from_array([
          ("query", Json::string("ok")),
          ("top_k", Json::number(1.5)),
        ]),
      ),
    ] {
    let out = provider.execute(make_ctx("session_search", bad_args))
    assert_true(out is ToolReportedError(..))
  }

  // Default SessionPort::read_range works via load() and handles past-the-end index.
  let past_end = provider.execute(
    make_ctx(
      "session_read",
      Json::object(
        Map::from_array([
          ("session_id", Json::string("other-s")),
          ("from_index", Json::number(99.0)),
        ]),
      ),
    ),
  )
  match past_end {
    Success(content~, ..) => assert_true(content.contains("is past the end"))
    _ => abort("expected past-the-end note")
  }

  // Backend failures invoke on_failure and return ToolReportedError without crashing turn.
  let bad_provider = SessionToolProvider(
    store=LeakySearchStore::{ fail_mode: true, },
    read_hydrated=fn(_) { None },
    on_failure=fn(msg) { failures.push(msg) },
  )
  let s_err = bad_provider.execute(
    make_ctx(
      "session_search",
      Json::object(Map::from_array([("query", Json::string("x"))])),
    ),
  )
  let r_err = bad_provider.execute(
    make_ctx(
      "session_read",
      Json::object(Map::from_array([("session_id", Json::string("other-s"))])),
    ),
  )
  assert_true(s_err is ToolReportedError(..))
  assert_true(r_err is ToolReportedError(..))
  assert_eq(failures.length(), 2)
}
