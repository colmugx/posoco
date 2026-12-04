///|
/// Community-owned payload ADT. Posoco never learns its shape: the sprint
/// lifecycle stays a closed, exhaustively matchable enum in this package.
#derive(Eq, Debug)
pub(all) enum SprintEvent {
  Started(Int32)
  Blocked(reason~ : String)
  Finished
}

///|
/// The community protocol adds its own constructor to Posoco's open event
/// type. No core file changes and no JSON codec are involved.
pub(all) extenum @events.Event += {
  SprintChanged(SprintEvent)
}

///|
/// Producer-side publish helper. The runtime tags the event with the
/// namespace bound to the capability, so this package cannot choose or forge
/// one.
pub fn publish_sprint(
  events : @events.Events,
  event : SprintEvent,
  scope~ : @types.EventScope? = None,
) -> Result[Unit, @events.EventError] {
  events.publish(SprintChanged(event), scope~)
}

///|
pub fn SprintEvent::describe(self : SprintEvent) -> String {
  match self {
    Started(sprint) => "started #\{sprint}"
    Blocked(reason~) => "blocked: " + reason
    Finished => "finished"
  }
}
