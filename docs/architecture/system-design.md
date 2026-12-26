# Bonito System Architecture & Processing Reuse

## Executive Summary

Bonito processes F1 25 UDP telemetry in **Python** (not C++). The architecture separates:

1. **Shared Processing Core** – Pure analytics functions used by both dashboard and agent
2. **API Layer** – FastAPI that throttles updates (10–20 Hz) for efficiency
3. **Two Independent Entrypoints** – Dashboard consumes WebSocket; Agent consumes tools

This design allows:
- Code reuse (write analytics once, call from both frontends)
- Independent scaling (agent latency doesn't block dashboard)
- Offline testing (replay recorded sessions without the game)

**Latency:** ~25–50 ms end-to-end (network-limited); **entirely acceptable for race engineering decisions** (which operate on second timescales).

---

## Architecture Layers

### Layer 1: Ingestion & State (Python asyncio)

```
┌─────────────────────────────────────────────────┐
│ Layer 1: Ingestion & Live State                 │
│ (Python asyncio, single process)                │
├─────────────────────────────────────────────────┤
│                                                  │
│  UDP Listener (port 20777)                       │
│    ↓ 60 Hz, ~100 packets/sec                     │
│  Packet Dispatcher (read header, route)          │
│    ↓ < 50 µs                                     │
│  Decoders (struct → Pydantic models)             │
│    ↓ < 200 µs per packet                         │
│  State Store (mutate CarState, SessionState)     │
│    ↓ < 500 µs                                    │
│  Live Models (Session, Cars[22], LapRecords)     │
│                                                  │
│  Throughput: 100s packets/sec                    │
│  Latency: ~1 ms per packet (from arrive to      │
│           state mutation complete)              │
│                                                  │
└─────────────────────────────────────────────────┘
```

**Key: Pre-allocated buffers, minimal GC pressure, event bus for internal pub/sub.**

### Layer 2: Shared Analytics (Pure Functions)

```
┌─────────────────────────────────────────────────┐
│ Layer 2: Shared Analytics Core                   │
│ (Pure functions, in src/bonito/analytics/)      │
├─────────────────────────────────────────────────┤
│                                                  │
│  Input: (State snapshot, historical LapRecords) │
│  Output: Derived metrics (wear%, fuel delta, etc)│
│                                                  │
│  Functions:                                      │
│  • get_tyre_degradation(car, laps)              │
│  • calculate_pit_window(fuel_burn, laps_left)   │
│  • compare_strategies(options)                   │
│  • gap_to_leader(car_index)                      │
│  • fuel_to_finish(burn_rate, tank, laps)         │
│  • and more...                                   │
│                                                  │
│  Reused By:                                      │
│  ✓ Dashboard (render every 50–100 ms)           │
│  ✓ Agent (tool calls for user questions)        │
│  ✓ Tests (pure, deterministic, offline)         │
│                                                  │
│  Latency: < 1 ms per call                        │
│                                                  │
└─────────────────────────────────────────────────┘
```

**Key: No I/O, no mutations of shared state, testable in isolation.**

### Layer 3: API & Distribution (FastAPI)

```
┌─────────────────────────────────────────────────┐
│ Layer 3: API & Distribution                      │
│ (FastAPI, WebSocket broadcaster)                │
├─────────────────────────────────────────────────┤
│                                                  │
│  REST Endpoints:                                 │
│  GET  /state/session       → current session     │
│  GET  /state/cars          → all 22 car states   │
│  GET  /state/car/{idx}     → single car          │
│  POST /query               → SQL over history    │
│                                                  │
│  WebSocket (@ 10–20 Hz):                         │
│  - Throttled state updates (diffs only)          │
│  - Subscribe to live updates                     │
│  - Chat messages from agent                      │
│                                                  │
│  Tool API (for agent):                           │
│  POST /api/tools/get_tyre_analysis               │
│  POST /api/tools/compare_strategies              │
│  POST /api/tools/query_session                   │
│  ... (all analytics functions exposed)           │
│                                                  │
│  Latency:                                        │
│  - REST: < 1 ms                                  │
│  - WebSocket: queued + throttled to 10–20 Hz    │
│  - Tool call: < 100 µs (pure function call)     │
│                                                  │
└─────────────────────────────────────────────────┘
```

**Key: Acts as facade; all data reads from Layer 1 state store, all analytics from Layer 2.**

### Layer 4: Consumers (Independent)

```
┌──────────────────────────────────────────┐
│ Consumer A: Dashboard                     │
├──────────────────────────────────────────┤
│                                           │
│ WebSocket client (10–20 Hz)               │
│   ↓ Receive state diffs                   │
│   ↓ Local React state update              │
│   ↓ Re-render (at most 60 Hz GPU)         │
│                                           │
│ Latency: 50–100 ms (mostly network)       │
│ Independent of agent latency              │
│                                           │
└──────────────────────────────────────────┘

┌──────────────────────────────────────────┐
│ Consumer B: Race Engineer Agent           │
├──────────────────────────────────────────┤
│                                           │
│ LLM + Tool Calling                        │
│   ↓ User question arrives                 │
│   ↓ LLM decides which tools to call       │
│   ↓ Tool server executes (< 1 ms)         │
│   ↓ LLM generates response (2–6 s)        │
│   ↓ Sent back via WebSocket               │
│                                           │
│ Latency: 2–6 s (LLM-bound)                │
│ Independent of dashboard latency          │
│                                           │
└──────────────────────────────────────────┘

┌──────────────────────────────────────────┐
│ Consumer C: Recorder & Storage            │
├──────────────────────────────────────────┤
│                                           │
│ Raw packets → Binary log                  │
│ Flushed periodically to Parquet           │
│ Queryable via DuckDB (SQL)                │
│                                           │
│ Latency: Async (doesn't block ingestion)  │
│                                           │
└──────────────────────────────────────────┘
```

---

## Information Flow Diagram

```
                    ┌─────────────────────┐
                    │ Gaming PC            │
                    │ EA SPORTS F1 25      │
                    │ 60 Hz UDP @ port     │
                    │ 20777                │
                    └────────────┬─────────┘
                                 │
                    UDP packet   ↓
         ┌───────────────────────────────────────┐
         │      Layer 1: Ingestion               │
         │  (Python asyncio)                     │
         │                                        │
         │  ┌──────────────────────────────────┐ │
         │  │ UDP Listen + Dispatch (< 50 µs)  │ │
         │  │ ↓                                 │ │
         │  │ Decode packet (< 200 µs)         │ │
         │  │ ↓                                 │ │
         │  │ Mutate State (< 500 µs)          │ │
         │  │ ├─ SessionState                  │ │
         │  │ ├─ CarState[0..21]               │ │
         │  │ └─ LapRecord[]                   │ │
         │  │ ↓                                 │ │
         │  │ [Event published internally]     │ │
         │  └──────────────────────────────────┘ │
         │                                        │
         └────────┬────────────────┬──────────────┘
                  │                │
                  │ Read state     │ Persist
                  │ (live models)  │ (async)
                  │                │
      ┌───────────▼────────────────▼──────────┐
      │ Layer 2: Analytics & Storage           │
      ├────────────────────────────────────────┤
      │                                         │
      │  ┌─────────────┐    ┌────────────────┐ │
      │  │ Analytics   │    │ Recorder       │ │
      │  │ (pure       │    │ (raw log +     │ │
      │  │  functions) │    │  parquet)      │ │
      │  └─────────────┘    └────────────────┘ │
      │                                         │
      └────────────────┬────────────────────────┘
                       │
           [Throttle to 10–20 Hz]
                       │
      ┌────────────────▼─────────────────────────┐
      │ Layer 3: FastAPI + WebSocket Broadcaster │
      ├──────────────────────────────────────────┤
      │                                           │
      │  State snapshots at 10–20 Hz             │
      │  Serialize to JSON (or binary)           │
      │  Publish to all connected WebSocket      │
      │  clients & tool clients                  │
      │                                           │
      └────────┬────────────────┬────────────────┘
               │                │
     ┌─────────▼──┐    ┌────────▼──────────────┐
     │ Dashboard  │    │ Agent Tool Server     │
     │ WebSocket  │    │ gRPC / REST endpoint  │
     │ Client     │    │ for tool calls        │
     │            │    │                       │
     │ [Browser]  │    │ [LLM + Tool Calling]  │
     │ 10–20 Hz   │    │ 2–6 s / question      │
     │ updates    │    │                       │
     └────────────┘    └───────────────────────┘
```

---

## Latency Analysis by Path

### Path 1: Dashboard Real-Time Update

```
Scenario: Speed changes in-game → Rendered on dashboard

T0:   UDP packet arrives with new speed value
T0+50µs:   Socket received, header extracted
T0+100µs:  Decoded to CarTelemetry model
T0+500µs:  State mutation: CarState[player].speed = new_speed
T0+1ms:    Event bus notifies subscribers
T0+1ms:    Dashboard subscriber checks throttle window

[If throttle window open]
T0+2ms:    Serialize state diff to JSON
T0+2.1ms:  Queue on WebSocket send buffer
T0+3ms:    Event loop iteration, send to network

[Network transit: 5–20 ms typical LAN]
T0+25ms:   Browser receives JSON frame
T0+26ms:   React setState() triggered
T0+27ms:   Component re-render
T0+40ms:   GPU render (next 60 Hz refresh, up to 16 ms)

Total: ~25–50 ms (network-limited, natural with 60 Hz UDP @ 16.7 ms)
```

**Assessment:** Acceptable. 50 ms is imperceptible for strategy decisions.

### Path 2: Agent Tool Call

```
Scenario: User asks "How are my tyres?" → Agent answers

T0:   Question sent to agent via chat API
T0+1ms:   LLM routing: select tools to call
T0+2ms:   Tool server dispatches: get_tyre_analysis(player)
T0+2.1ms: Function reads CarState[player] + LapRecords[] from Layer 1
T0+2.5ms: Degradation model runs (~500 µs)
T0+2.6ms: Returns {wear: 58%, rate: 0.08, cliff: 9 laps}

[LLM generation: 2–6 seconds]
T0+6s:    LLM receives tool result
T0+6.1s:  Generates natural language response
T0+6.2s:  Response sent via WebSocket to chat

Total: ~6+ seconds (LLM-bound, NOT pipeline-bound)
```

**Assessment:** Entirely LLM-bound. No optimization of Layer 1 would materially help here.

---

## Implementation Timeline

### Phase 0: Prove Python Throughput (Current)
- [x] Packet scaffold and basic UDP listener
- [ ] Profile UDP receive time (target: < 50 µs)
- [ ] Profile decode time (target: < 200 µs)
- [ ] Measure total hot path (target: < 1 ms)

### Phase 1: Web Dashboard (Python + FastAPI)
- [ ] Implement state mutations (CarState, SessionState)
- [ ] Build analytics functions (tyre degradation, fuel, pit windows)
- [ ] WebSocket broadcaster (throttled to 10–20 Hz)
- [ ] Browser frontend (React or Svelte)
- [ ] E2E test with live game

### Phase 2: Agent (Tool Calling LLM)
- [ ] Expose analytics as tool functions
- [ ] Tool server (REST or gRPC endpoint)
- [ ] LLM integration (Claude, GPT-4, etc.)
- [ ] Chat UI in dashboard
- [ ] Agent evaluation dataset

### Phase 3 (Optional): C++ Dashboard
- [ ] Only if profiling shows browser is bottleneck
- [ ] Protocol Buffers or custom binary format
- [ ] Qt or Electron native frontend
- [ ] Consumes same Python WebSocket API

---

## Decision Matrix: Python vs C++

| Factor | Python | C++ |
|--------|--------|-----|
| **Ingestion latency** | ~300–500 µs/packet | ~100–200 µs/packet |
| **Benefit** | 1–2% per frame at 60 Hz; not user-visible |
| **Code reuse** | ✓ Single codebase for analytics | ✗ Requires bindings or dual implementation |
| **Developer velocity** | ✓ Fast iteration | ✗ Compilation + debugging overhead |
| **Memory safety** | ✗ GC potential pause | ✓ Deterministic |
| **Learning curve** | ✓ Familiar to Python team | ✗ Steeper |
| **Ecosystem** | ✓ Rich (Pydantic, FastAPI, etc.) | ✗ Requires hand-rolled serialization |
| **Testing** | ✓ Easy offline replay | △ More setup |

**Verdict:** Python now, revisit only if profiling shows real bottleneck in production.

---

## Code Layout

```
src/bonito/
├── __init__.py
├── config.py                 # Settings (pydantic)
├── ingestion/                # Layer 1: UDP + packet decoders
│   ├── __init__.py
│   ├── listener.py           # asyncio UDP listener
│   ├── dispatcher.py         # Route by packet ID
│   └── decoders/
│       ├── car_telemetry.py
│       ├── lap_data.py
│       └── ...
├── state/                    # Layer 1: Live models
│   ├── __init__.py
│   ├── models.py             # Pydantic/dataclass definitions
│   └── store.py              # Mutable state container
├── analytics/                # Layer 2: Shared analytics
│   ├── __init__.py
│   ├── tyre.py               # Degradation model
│   ├── fuel.py               # Fuel burn model
│   ├── strategy.py           # Pit window & simulation
│   └── gap.py                # Gap analysis
├── storage/                  # Layer 2: Recording & persistence
│   ├── __init__.py
│   ├── recorder.py           # Raw binary log writer
│   └── parquet_writer.py     # Columnar storage
├── api/                      # Layer 3: FastAPI
│   ├── __init__.py
│   ├── app.py                # FastAPI app
│   ├── websocket.py          # Broadcaster
│   └── tools.py              # Tool endpoints for agent
├── agent/                    # Consumers: LLM orchestration
│   ├── __init__.py
│   ├── prompts.py
│   ├── tools.py              # Tool definitions (wrap analytics)
│   └── evaluator.py          # Agent eval harness
├── mcp/                      # Consumers: MCP server
│   ├── __init__.py
│   └── server.py
└── cli.py                    # CLI: listen | record | replay | serve
```

---

## Validation Checklist

- [ ] UDP listener achieves < 50 µs per packet
- [ ] Decode time measured and logged (< 200 µs target)
- [ ] State mutations measured (< 500 µs target)
- [ ] WebSocket latency measured (< 100 ms E2E target)
- [ ] Dashboard renders at 60 Hz on target platform
- [ ] Agent tool calls return in < 100 µs
- [ ] No GC pauses during active race (profile with py-spy)
- [ ] Recorded session replays deterministically
- [ ] Live and replay modes produce identical state
