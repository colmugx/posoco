# Posoco quickstart

This is a complete, no-network MoonBit executable. It uses only the stable
public `Agent(exts~, config~, events~)` API and public extension ports:

- `QuickstartModel` implements `ModelPort` and returns one fixed completion.
- `QuickstartSessionPort` implements `SessionPort` in memory.
- `QuickstartExtension` declares both ports, a `Lifecycle`, and its required
  `Events` capability in one production-style `ExtensionManifest`.
- `QuickstartReporter` is a plain object, not an extension: the host gives it an
  owner-bound `Events` value before the Agent is constructed, and it publishes
  typed values before and after the Agent takes the resource over.
- A typed startup event demonstrates extension publishing and host subscription
  without a JSON protocol, a subscriber trait, or an internal runtime factory.

The model has no API key and performs no HTTP request. The local `moon.work`
resolves `colmugx/posoco` to this checkout's repository root (`../..`), so the
example can be checked and run without fetching Posoco from a registry.

From the repository root:

```bash
moon -C examples/quickstart check --target native --deny-warn --output-json .
moon -C examples/quickstart test --target native --deny-warn --output-json .
moon -C examples/quickstart run --target native .
```

The tests verify user + assistant session persistence, typed event delivery,
namespace filtering, one-time startup, no replay, idempotent cancellation,
publishing from a plain object before the Agent exists, the grant surviving the
takeover, and closed capabilities after shutdown.

The executable checks receipt of the startup event and prints only:

```text
Hello from the Posoco quickstart.
```

## Typed events, step by step

1. **Define a protocol.** [`events.mbt`](events.mbt) declares the closed
   `QuickstartProgress` ADT and extends the shared `@posoco.Event` with
   `QuickstartChanged(QuickstartProgress)`. A reusable community protocol can
   put these declarations in its own public package; consumers import that
   package and match its constructor, leaving a wildcard for other protocols.
2. **Create the resource.** [`main.mbt`](main.mbt) starts with
   `let system = @posoco.EventSystem()`. The host owns this value; `Agent` never
   creates it implicitly, and one `EventSystem` is taken over by exactly one
   Agent.
3. **Let a plain object publish.** `system.publisher(owner="quickstart_reporter")`
   returns the object's own `Events`. `QuickstartReporter` needs no `Lifecycle`
   and holds no Agent reference; it publishes into `Extension("quickstart_reporter")`
   both before composition and after the takeover.
4. **Declare and obtain the extension capability.** The extension manifest
   includes `requires: [@posoco.Capability::Events]` and `lifecycle: [self]`.
   `Lifecycle::on_compose` obtains `view.events()` and stores it. There is no bus
   to construct, register globally, or inject manually.
5. **Listen before publishing.** Before composition the host calls
   `system.subscribe(handler, namespace_=Some(Extension("quickstart_reporter")))`;
   for the extension it calls
   `agent.subscribe_events(handler, namespace_=Some(Extension("quickstart")))`
   before the first `run_turn`. Both share the same resource. The callback
   matches `QuickstartChanged(Started)`; `namespace_` is the actual API label
   (`namespace` is a MoonBit keyword).
6. **Publish a value.** `Lifecycle::on_start` calls
   `events.publish(QuickstartChanged(Started))`. It runs once inside the first
   turn, after composition. The system binds the source namespace at grant time:
   the manifest id (`"quickstart"`) for extensions, the host-supplied owner for
   plain publishers.
7. **Release and close.** The returned `Subscription` has idempotent `cancel()`.
   `agent.shutdown()` closes the resource and releases its listeners; publisher
   grants, publishes and subscriptions then return `Err(Closed)`.

Extension-to-extension listening uses the same `events.subscribe(handler,
namespace_=...)` API from the composed capability. `None` listens to all
namespaces; a filter selects either `Extension(id)` or the reserved `Posoco`
namespace. Core notifications carry `Core(TurnEvent)` (declared in
`colmugx/posoco/events`); legacy `Observer` remains a core-only adapter on the
same event system. `Hook` still performs pipeline interception, not pub/sub.

Resource rules: publishing/subscribing before takeover is supported and never
replayed; a second `Agent` given the same `EventSystem` raises
`CompositionError::EventSystemAlreadyOwned` while the first keeps running; any
construction failure after takeover closes the resource and revokes granted
capabilities; a failed or cancelled turn does not close it; the host cannot close
an owned resource directly (`Err(Owned)`), only `Agent::shutdown` can. Blank
owners fail with `Err(InvalidOwner)`, and everything returns `Err(Closed)` after
the resource closes. See [`src/events/MIGRATION.md`](../../src/events/MIGRATION.md)
for the full contract and error table.

Handlers are synchronous and non-raising. Delivery is ordered, reentrant
publishes queue rather than recurse, and late listeners receive no history.
Community payloads should be immutable values. For session/run attribution,
pass `scope=Some(...)` when publishing; this Agent-wide startup event has no
session scope. An `Events` manifest id must be unique within the Agent.

The example keeps errors visible. `Agent` composition still raises typed
`CompositionError` values for invalid manifests (for example, a missing model
or tool collision). `SessionPort` is optional; omitting it produces an
ephemeral Agent. The fixed model's unsupported `compact` operation raises
`ModelError::ResponseParse` instead of silently falling back.
