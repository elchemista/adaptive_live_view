# Adaptive LiveView demo

This Phoenix application exercises the local `adaptive_live_view` dependency with SQLite. The adaptive board at `/` and the native LiveView baseline at `/baseline` share the same domain functions and database.

```sh
mix setup
mix phx.server
mix test
```

Open [localhost:4000](http://localhost:4000) in two tabs and select **Simulate 95% load**. Both tabs enter Degraded. Save a few profile names, toggle the like and send a message. The board projects saved changes immediately and shows the pending count. **Clear simulated load** starts the transition through Recovery back to Normal. **Ping server** exercises a native LiveComponent event throughout. The canonical version increments with every committed mutation.

Start with `ADAPTIVE_DEMO_SCHEDULER=true mix phx.server` to enable the real BEAM scheduler sensor at 90%. The [profiling harness](bench/README.md) includes an automated load trigger and [the measured results](bench/results.md).

The demo assigns each browser a signed anonymous session. A second tab shares that session. A separate browser context gets its own profile and like, and both contexts can see committed messages in the shared room. **New demo session** revokes the previous session and isolates its journal from the new session. The simulation and manual capacity controls are available in development and test.

To run a second dev instance, set `PORT` and `ADAPTIVE_DEMO_DATABASE` for both setup and startup.

```sh
mkdir -p tmp
ADAPTIVE_DEMO_DATABASE=tmp/demo.db mix setup
ADAPTIVE_DEMO_DATABASE=tmp/demo.db PORT=4107 mix phx.server
```

Profile and like mutations set the desired value and use last-write-wins semantics. Chat messages append to the room, with the most recent 100 messages in the projection. SQLite commits the deduplication record, the mutation and the version in the same transaction. Retrying the same operation ID and content after a lost acknowledgement returns the recorded outcome. PubSub publishes a refresh signal after commit.
