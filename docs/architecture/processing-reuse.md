# Shared Processing Logic & Entrypoints

## Core Concept

The **same analytics functions** are called by both the dashboard and the agent. This is the key architectural pattern that enables:

1. **Code reuse** – write once, use twice
2. **Consistency** – both frontends see identical results
3. **Testability** – pure functions are easy to test in isolation
4. **Maintenance** – bug fixes apply to both consumers

---

## The Shared Processing Core

```
┌──────────────────────────────────────────────────────────────┐
│                  SHARED ANALYTICS LAYER                      │
│           (src/bonito/analytics/*.py)                        │
│                                                               │
│  Pure Functions: Input (State) → Output (Results)            │
│  No I/O, No side effects, No shared mutable state            │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ Function: get_tyre_degradation(car_state, lap_records) │ │
│  │ Returns:  {wear%, rate s/lap, cliff_laps}              │ │
│  │ Time:     < 500 µs                                      │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ Function: calculate_fuel_to_finish(burn, tank, laps)   │ │
│  │ Returns:  {delta_kg, needs_lift_and_coast, laps_ok}    │ │
│  │ Time:     < 100 µs                                      │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ Function: compare_strategies(options, state)           │ │
│  │ Returns:  [{strategy, total_time, pit_laps}]           │ │
│  │ Time:     < 2 ms                                        │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ Function: gap_to_leader(car_index, car_states)         │ │
│  │ Returns:  {gap_s, rate_s_per_lap, closing}            │ │
│  │ Time:     < 100 µs                                      │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                               │
│  ┌─────────────────────────────────────────────────────────┐ │
│  │ Function: get_pit_loss_estimate(track, car_state)     │ │
│  │ Returns:  {pit_loss_s, pit_time_estimate}              │ │
│  │ Time:     < 50 µs (lookup)                             │ │
│  └─────────────────────────────────────────────────────────┘ │
│                                                               │
│  ... (more analytics functions)                             │
│                                                               │
└──────────────────────────────────────────────────────────────┘
              ↑                                      ↑
              │                                      │
        [Called by Dashboard]              [Called by Agent]
```

---

## Entrypoint 1: Dashboard

### Execution Flow

```
┌────────────────────────────────────────────────────────────────┐
│                      DASHBOARD ENTRYPOINT                       │
│                   (Runs continuously)                           │
└────────────────────────────────────────────────────────────────┘

[User runs: bonito serve --port 20777 --mode live]

START:
  │
  ├─→ Initialize ingestion task
  │     └─→ Start UDP listener (20777)
  │
  ├─→ Initialize state store
  │     └─→ Create: SessionState, CarState[22], LapRecords
  │
  ├─→ Initialize analytics engine
  │     └─→ Load models (tyre degradation params, etc.)
  │
  ├─→ Start FastAPI server on :8000
  │     └─→ Setup REST endpoints
  │     └─→ Setup WebSocket on /ws
  │
  │   [In parallel]
  │
  ├─→ Main loop: receive UDP packets
  │     For each packet:
  │       1. Decode → new data
  │       2. Mutate state
  │       3. Publish event on internal bus
  │       4. Continue to next packet (no blocking)
  │
  ├─→ Dashboard subscriber task
  │     Runs independently on event bus
  │     Checks throttle window (10–20 Hz)
  │     If update needed:
  │       1. Read current state (CarState, SessionState)
  │       2. Call analytics functions:
  │          - get_tyre_degradation()
  │          - calculate_fuel_to_finish()
  │          - gap_to_leader()
  │          - ... (compute all visible panels)
  │       3. Serialize all results to JSON
  │       4. Push over WebSocket to all connected clients
  │       5. Sleep until next throttle window
  │
  │   [In parallel]
  │
  ├─→ Storage task (independent)
  │     Write packets to raw binary log (async)
  │     Periodically flush to Parquet
  │
  │   [When client connects]
  │
  ├─→ Client: WebSocket connection
  │     GET http://localhost:8000
  │     Open WebSocket handshake
  │     Subscribe to updates (10–20 Hz)
  │
  ├─→ Browser: React app
  │     Receives JSON diffs
  │     setState() → re-render
  │     Render at GPU refresh rate (60 Hz)
  │
  └─→ [Live until race ends or server stopped]

Consumers reading from shared state:
  ✓ Dashboard WebSocket task
  ✓ Agent tool server (if running)
  ✓ Storage recorder

All independent; latency of one doesn't block others.
```

### Code Outline

```python
# src/bonito/cli.py
@click.command()
@click.option('--port', default=20777)
@click.option('--mode', type=click.Choice(['live', 'replay']))
def serve(port, mode):
    """
    Launch the dashboard server.

    - Starts UDP listener
    - Initializes state store
    - Runs FastAPI + WebSocket on :8000
    - Streams updates at 10–20 Hz
    """

    # Create global state store
    state = RaceState()

    # Create analytics engine
    analytics = AnalyticsEngine(state)

    # Create ingestion task
    ingestion_task = asyncio.create_task(
        ingest_udp_packets(state, port=port)
    )

    # Create dashboard broadcaster task
    dashboard_task = asyncio.create_task(
        broadcast_dashboard_updates(state, analytics, throttle_hz=10)
    )

    # Create storage task
    storage_task = asyncio.create_task(
        record_packets_async(state)
    )

    # Start FastAPI server
    app = create_api_app(state, analytics)
    uvicorn.run(app, host='0.0.0.0', port=8000)
```

---

## Entrypoint 2: Agent

### Execution Flow

```
┌────────────────────────────────────────────────────────────────┐
│                     AGENT ENTRYPOINT                            │
│        (Attached to live session or replay session)            │
└────────────────────────────────────────────────────────────────┘

[Dashboard server already running on :8000]

START (Agent server on :8001):
  │
  ├─→ Connect to state store
  │     └─→ Read live models from shared memory / API
  │
  ├─→ Initialize LLM client
  │     └─→ Load API key, model selection
  │
  ├─→ Register tool functions
  │     └─→ Wrap analytics functions as tools:
  │         - get_tyre_analysis(car_index)
  │         - compare_strategies(options)
  │         - query_session(sql)
  │         - ... (all from analytics layer)
  │
  ├─→ Start tool server on :8001
  │     └─→ POST /api/tools/{tool_name}
  │
  │   [When user asks a question]
  │
  ├─→ Question arrives via chat API
  │     │
  │     ├─→ 1. Send to LLM with tool definitions
  │     │
  │     ├─→ 2. LLM reasons and decides which tool(s) to call
  │     │        Example: "get_tyre_degradation(0), gap_to_leader(0)"
  │     │
  │     ├─→ 3. Tool dispatcher routes to functions
  │     │        └─→ Read state (CarState[0], LapRecords, etc.)
  │     │        └─→ Call analytics function (< 500 µs)
  │     │        └─→ Return result dict
  │     │
  │     ├─→ 4. Collect all tool results
  │     │
  │     ├─→ 5. Send results back to LLM
  │     │
  │     ├─→ 6. LLM generates natural language answer (2–6 s)
  │     │        Example: "Your rear-left is at 58% wear and degrading
  │     │                  0.08 s per lap. At this rate you'll hit the
  │     │                  cliff in 9 laps."
  │     │
  │     └─→ 7. Send response back via WebSocket chat
  │
  │   [In parallel]
  │
  ├─→ State store continuously updated
  │     by ingestion task (dashboard server)
  │     Agent always reads latest state
  │
  │   [In parallel]
  │
  ├─→ Dashboard continues updating normally
  │     Agent tool calls don't block dashboard
  │     Dashboard doesn't block tool calls
  │
  └─→ [Live until race ends or agent stopped]

Key: Agent is decoupled
  ✓ Doesn't depend on dashboard latency
  ✓ Doesn't update dashboard (unless via chat)
  ✓ All tool calls read from same state store
```

### Code Outline

```python
# src/bonito/agent/orchestrator.py
class RaceEngineerAgent:
    def __init__(self, state_store, analytics_engine):
        self.state = state_store
        self.analytics = analytics_engine
        self.llm = AnthropicClient()  # or OpenAI, etc.
        self.tools = self._define_tools()

    def _define_tools(self):
        """Wrap analytics functions as LLM tools."""
        return [
            {
                "name": "get_tyre_analysis",
                "description": "...",
                "fn": self.analytics.get_tyre_degradation,
            },
            {
                "name": "compare_strategies",
                "description": "...",
                "fn": self.analytics.compare_strategies,
            },
            # ... more tools
        ]

    async def answer_question(self, question: str) -> str:
        """
        Process user question through LLM + tool calling.
        """
        # 1. Send to LLM
        messages = [
            {"role": "system", "content": self.system_prompt()},
            {"role": "user", "content": question},
        ]

        response = self.llm.chat.completions.create(
            model="claude-3-5-sonnet",
            messages=messages,
            tools=self.tools,  # Definitions
        )

        # 2. If tool call, execute
        if response.stop_reason == "tool_use":
            tool_results = []
            for tool_call in response.tool_calls:
                fn = self._get_tool_fn(tool_call.name)
                result = fn(**tool_call.arguments)
                tool_results.append({
                    "tool_use_id": tool_call.id,
                    "content": result,
                })

            # 3. Send tool results back to LLM
            messages.append({"role": "assistant", "content": response.content})
            messages.append({"role": "user", "content": tool_results})

            response = self.llm.chat.completions.create(
                model="claude-3-5-sonnet",
                messages=messages,
            )

        # 4. Return final answer
        return response.content[0].text
```

---

## Running Both Simultaneously

### Scenario: Dashboard + Agent on Same Host

```
Terminal 1: Dashboard Server
$ bonito serve --port 20777 --mode live
  → Listening on 0.0.0.0:8000 (WebSocket)
  → Ingesting UDP packets
  → Publishing state updates @ 10 Hz
  → Ready for browser clients

Terminal 2: Agent Server
$ bonito agent --state-url=http://localhost:8000 --port 8001
  → Connected to dashboard state store
  → LLM listening for chat
  → Ready to answer questions

Browser:
$ open http://localhost:8000
  → Dashboard renders live
  → Chat panel talks to :8001 (agent)
  → Agent calls analytics from same state store
  → Both see identical data
```

**Result:** Dashboard and agent run independently; both read from shared state; latency of one doesn't affect the other.

---

## Running Replay Mode (No Game)

```
Terminal 1: Replay Session
$ bonito replay data/sessions/session_20261215.bin --speed 1.0 --port 8000
  → Reads recorded packets from file
  → Feeds through same ingestion pipeline
  → Produces identical state as live
  → Dashboard available at :8000

Terminal 2: Agent (Optional)
$ bonito agent --state-url=http://localhost:8000 --port 8001
  → Queries same state (which is replayed)
  → Can answer questions about past session
  → Developer can test new tools offline

Developer:
$ pytest tests/agent/test_tyre_degradation.py
  → Uses recorded session fixture
  → Calls analytics functions directly (pure)
  → Offline, deterministic, fast
```

**Result:** Exact same code path, whether live or replayed. Everything testable offline.

---

## Comparison: Path Divergence

```
                    ┌──────────────────────┐
                    │  Ingestion Layer     │
                    │ (UDP packets → state)│
                    └──────────┬───────────┘
                               │
                 [Live State Store (shared)]
                               │
                ┌──────────────┴──────────────┐
                │                             │
        [Dashboard Task]              [Agent Task]
        (runs @ 10–20 Hz)             (runs on demand)
                │                             │
        ┌──────▼─────────┐          ┌────────▼────────┐
        │                │          │                 │
        │ Read state     │          │ Read state      │
        │ ↓              │          │ ↓               │
        │ Call:          │          │ Call:           │
        │ - tyre()       │          │ - tyre()        │
        │ - fuel()       │          │ - fuel()        │
        │ - gap()        │          │ - gap()         │
        │ - ... (all)    │          │ - strategy()    │
        │ ↓              │          │ - ... (as needed)
        │ Serialize JSON │          │ ↓               │
        │ ↓              │          │ Format for LLM  │
        │ Push WebSocket │          │ ↓               │
        │ @ 10 Hz        │          │ LLM generates   │
        │ (throttled)    │          │ response (2–6s) │
        │                │          │ ↓               │
        └────────────────┘          │ Send via chat   │
                │                   │                 │
                └────────┬──────────┘
                         │
                    Browser displays
                    + Chat shows response
```

**Key:** Divergence is minimal. Both call same functions, same code path. Differences are:
1. **Throttling**: Dashboard @ 10–20 Hz, agent on demand
2. **Latency impact**: Dashboard limited by network/rendering; agent by LLM
3. **Consumer logic**: Dashboard pushes JSON; agent calls tools

---

## Testing Strategy

### Unit Tests (Pure Functions)

```python
# tests/analytics/test_tyre_degradation.py
def test_tyre_degradation_simple():
    # Create test state
    car = CarState(tyres=TyreState(wear=[50, 52, 48, 55]))
    laps = [LapRecord(...), LapRecord(...)]

    # Call function directly (pure)
    result = get_tyre_degradation(car, laps)

    # Assert
    assert result.wear_pct == 51.25
    assert result.cliff_laps == pytest.approx(10, abs=1)
```

### Integration Tests (With Recorded Session)

```python
# tests/e2e/test_dashboard_live_session.py
@pytest.mark.asyncio
async def test_dashboard_updates_with_recorded_packets():
    # Load recorded session
    session = load_fixture("session_fp_miami.bin")

    # Replay through ingestion
    state = RaceState()
    async for packet in replay_packets(session):
        await ingest_packet(state, packet)

    # Query analytics
    tyre_analysis = get_tyre_degradation(state.car[0], state.lap_records)

    # Assert against expected (golden)
    assert_tyre_analysis_matches_golden(tyre_analysis, "fp_miami_golden.json")
```

### Live Testing (With Game)

```bash
# Terminal: Dashboard server
$ bonito serve --port 20777 --debug

# Browser: open http://localhost:8000/debug
# View:
#   - Packet latency histogram
#   - State update latency
#   - WebSocket push latency
#   - Analytics compute time
```

---

## Summary

| Aspect | Detail |
|--------|--------|
| **Shared Processing** | Analytics functions in `src/bonito/analytics/` |
| **Dashboard** | Calls analytics @ 10–20 Hz, renders in browser |
| **Agent** | Calls analytics on demand, LLM 2–6 s per question |
| **State** | Single source of truth, read by both consumers |
| **Latency** | Dashboard: 50–100 ms E2E; Agent: LLM-bound |
| **Independence** | Dashboard latency ≠ agent latency |
| **Testing** | Pure functions testable offline; replay mode identical to live |
| **Scalability** | Multi-process later (shared memory / gRPC); same code |
