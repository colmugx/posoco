///|
fn EventRuntime::publish(
  self : EventRuntime,
  namespace_ : @events.EventNamespace,
  scope : @types.EventScope?,
  event : @events.Event,
) -> Result[Unit, @events.EventError] {
  if self.closed.val {
    return Err(Closed)
  }
  self.enqueue(namespace_, scope, event)
  Ok(())
}

///|
fn EventRuntime::enqueue(
  self : EventRuntime,
  namespace_ : @events.EventNamespace,
  scope : @types.EventScope?,
  event : @events.Event,
) -> Unit {
  if self.listeners.is_empty() && !self.delivering.val {
    return
  }
  // Core payloads are copied at the enqueue boundary: a producer that keeps
  // mutating the value it handed over cannot change what listeners see.
  let core = match event {
    @events.Core(core_event) =>
      Some(@event_snapshot.snapshot_turn_event(core_event))
    _ => None
  }
  self.queue.push({ namespace_, scope, event, core, })
  self.drain()
}

///|
let max_drain_batches : Int32 = 1024

///|
fn EventRuntime::drain(self : EventRuntime) -> Unit {
  if self.delivering.val {
    return
  }
  self.delivering.val = true
  defer {
    self.delivering.val = false
  }
  let mut batches = 0
  while !self.queue.is_empty() &&
        !self.closed.val &&
        batches < max_drain_batches {
    batches = batches + 1
    let batch = self.queue.copy()
    self.queue.clear()
    let listeners = self.listeners.copy()
    for queued in batch {
      if self.closed.val {
        break
      }
      let single_listener = listeners.length() == 1
      for listener in listeners {
        if self.closed.val {
          break
        }
        if listener_accepts(listener, queued.namespace_) {
          (listener.handler)(envelope_of(queued, copy_core=!single_listener))
        }
      }
    }
  }
}

///|
fn listener_accepts(
  listener : Listener,
  namespace_ : @events.EventNamespace,
) -> Bool {
  match listener.namespace_ {
    Some(filtered) => filtered == namespace_
    None => true
  }
}

///|
fn envelope_of(
  queued : QueuedEvent,
  copy_core~ : Bool = true,
) -> @events.EventEnvelope {
  match queued.core {
    Some(core) =>
      EventEnvelope(
        namespace_=queued.namespace_,
        scope=queued.scope,
        event=@events.Core(
          if copy_core {
            @event_snapshot.snapshot_turn_event(core)
          } else {
            core
          },
        ),
      )
    None =>
      EventEnvelope(
        namespace_=queued.namespace_,
        scope=queued.scope,
        event=queued.event,
      )
  }
}
