///|
pub(all) struct CursorState {
  cursor : Int32
  dirty : Bool
}

///|
pub fn cursor_init() -> CursorState where {
  proof_ensure: result => {
    cursor_inv(result) && result.cursor == 0 && !result.dirty
  },
} {
  { cursor: 0, dirty: false, }
}

///|
pub fn set_cursor_checked(
  state : CursorState,
  next_cursor : Int32,
) -> CursorState where {
  proof_require: cursor_inv(state),
  proof_ensure: result => {
    cursor_inv(result) &&
    result.dirty == state.dirty &&
    (next_cursor >= 0 → result.cursor == next_cursor) &&
    (next_cursor < 0 → result.cursor == 0)
  },
} {
  let clamped = if next_cursor < 0 { 0 } else { next_cursor }
  { cursor: clamped, dirty: state.dirty, }
}

///|
pub fn advance_one_if_clean(
  state : CursorState,
) -> CursorState where {
  proof_require: cursor_inv(state) && state.cursor < 2_147_483_647,
  proof_ensure: result => {
    cursor_inv(result) &&
    result.dirty == state.dirty &&
    result.cursor >= state.cursor &&
    (state.dirty → result.cursor == state.cursor) &&
    (!state.dirty → result.cursor == state.cursor + 1)
  },
} {
  if state.dirty {
    state
  } else {
    { cursor: state.cursor + 1, dirty: false, }
  }
}

///|
pub fn mark_dirty(
  state : CursorState,
) -> CursorState where {
  proof_require: cursor_inv(state),
  proof_ensure: result => {
    cursor_inv(result) && result.cursor == state.cursor && result.dirty
  },
} {
  { cursor: state.cursor, dirty: true, }
}

///|
pub fn mark_clean(
  state : CursorState,
) -> CursorState where {
  proof_require: cursor_inv(state),
  proof_ensure: result => {
    cursor_inv(result) && result.cursor == state.cursor && !result.dirty
  },
} {
  { cursor: state.cursor, dirty: false, }
}

///|
pub fn evict_settled_to_window(
  pending : Int32,
  settled : Int32,
  max_pending : Int32,
  window_cap : Int32,
) -> Int32 where {
  proof_require: 0 <= pending &&
  pending <= max_pending &&
  0 <= settled &&
  max_pending <= window_cap,
  proof_ensure: kept_settled => {
    0 <= kept_settled &&
    kept_settled <= settled &&
    window_bounded(pending, kept_settled, max_pending, window_cap)
  },
} {
  let max_settled = window_cap - pending
  if settled > max_settled {
    max_settled
  } else {
    settled
  }
}
