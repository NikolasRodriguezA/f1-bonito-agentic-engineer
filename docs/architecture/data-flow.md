# Bonito Data Flow Architecture

## Overview

This document describes the **complete data flow** from UDP packet arrival to final output (dashboard render, agent decision). Key principle: **shared processing logic, independent consumers**.

---

## End-to-End Flow Diagram

```mermaid
graph TB
    subgraph GAME["Gaming PC"]
        GAME_ENGINE["EA SPORTS F1 25<br/>@ 60 Hz UDP"]
    end

    subgraph INGESTION["Ingestion Layer<br/>(asyncio, Python)"]
        UDP["UDP Listener<br/>Port 20777"]
        DISPATCH["Packet Dispatcher<br/>(match packet ID)"]
        DECODE["Packet Decoder<br/>(struct → Pydantic model)"]
    end

    subgraph STATE["State Layer<br/>(In-Memory)"]
        SESSION_STATE["SessionState<br/>(track, weather, laps)"]
        CAR_STATE["CarState[22]<br/>(position, tyres, fuel, etc)"]
        LAP_REC["LapRecord Table<br/>(per-lap aggregates)"]
    end

    subgraph ANALYTICS["Analytics Layer<br/>(Pure Functions)"]
        TYRE_DEGRAD["Tyre Degradation<br/>(k_deg, wear trajectory)"]
        FUEL["Fuel Model<br/>(burn rate, finish delta)"]
        STRATEGY["Strategy Sim<br/>(pit window, undercut)"]
        GAP["Gap Analysis<br/>(vs leader, rivals)"]
    end

    subgraph STORAGE["Storage Layer"]
        REC["Raw Recorder<br/>(binary log)"]
        PARQUET["Parquet Writer<br/>(columnar)"]
        DUCKDB["DuckDB<br/>(SQL query engine)"]
    end

    subgraph API["API & Distribution<br/>(FastAPI)"]
        REST["REST Endpoints<br/>(/state, /history, etc)"]
        WEBSOCKET["WebSocket Broadcaster<br/>(throttled to 10–20 Hz)"]
        TOOL_API["Tool Server<br/>(agent calls)"]
    end

    subgraph DASHBOARD_FE["Dashboard Frontend"]
        WS_CLIENT["WebSocket Client<br/>(10–20 Hz receive)"]
        PARSER["JSON Parser<br/>(deserialize diffs)"]
        REACT["React/Svelte<br/>(state management)"]
        GPU["GPU Render<br/>(@ 60 Hz)"]
    end

    subgraph AGENT["Race Engineer Agent<br/>(LLM + Tool Calling)"]
        LLM["LLM<br/>(Claude, GPT-4, etc)"]
        TOOL_CALL["Tool Dispatch<br/>(call Python functions)"]
        RESPONSE["Format Answer<br/>(natural language)"]
    end

    %% Flow from game
    GAME_ENGINE -->|UDP packet| UDP

    %% Ingestion pipeline
    UDP --> DISPATCH
    DISPATCH --> DECODE

    %% Decode → State
    DECODE --> SESSION_STATE
    DECODE --> CAR_STATE
    DECODE --> LAP_REC

    %% State → Analytics (pure functions, no mutation)
    SESSION_STATE --> TYRE_DEGRAD
    SESSION_STATE --> FUEL
    SESSION_STATE --> STRATEGY
    SESSION_STATE --> GAP

    CAR_STATE --> TYRE_DEGRAD
    CAR_STATE --> FUEL
    CAR_STATE --> GAP

    LAP_REC --> TYRE_DEGRAD
    LAP_REC --> FUEL
    LAP_REC --> STRATEGY

    %% State → Storage (independent task)
    DECODE --> REC
    REC --> PARQUET
    PARQUET --> DUCKDB

    %% State → API (via throttled broadcaster)
    SESSION_STATE --> WEBSOCKET
    CAR_STATE --> WEBSOCKET
    TYRE_DEGRAD --> WEBSOCKET
    FUEL --> WEBSOCKET
    GAP --> WEBSOCKET

    %% API → Dashboard
    WEBSOCKET --> WS_CLIENT
    REST --> WS_CLIENT
    WS_CLIENT --> PARSER
    PARSER --> REACT
    REACT --> GPU

    %% API → Agent (tool server)
    TOOL_API --> TOOL_CALL
    SESSION_STATE --> TOOL_CALL
    CAR_STATE --> TOOL_CALL
    ANALYTICS --> TOOL_CALL
    DUCKDB --> TOOL_CALL

    LLM --> TOOL_CALL
    TOOL_CALL --> RESPONSE
    RESPONSE -->|via chat API| WEBSOCKET

    %% Styling
    classDef external fill:#ff6b6b,color:#fff
    classDef ingestion fill:#4c6ef5,color:#fff
    classDef state fill:#15aabf,color:#fff
    classDef analytics fill:#51cf66,color:#fff
    classDef storage fill:#ffa94d,color:#fff
    classDef api fill:#cc5de8,color:#fff
    classDef consumer fill:#69db7c,color:#000

    class GAME external
    class UDP,DISPATCH,DECODE ingestion
    class SESSION_STATE,CAR_STATE,LAP_REC state
    class TYRE_DEGRAD,FUEL,STRATEGY,GAP analytics
    class REC,PARQUET,DUCKDB storage
    class REST,WEBSOCKET,TOOL_API api
    class WS_CLIENT,PARSER,REACT,GPU,LLM,TOOL_CALL consumer
```

---

## Detailed Latency Path

### Path A: Dashboard Real-Time Update

```
Packet arrives (T0)
  ↓ [< 50 µs]
UDP socket receives
  ↓ [< 50 µs]
Dispatch reads header (packet ID)
  ↓ [< 100 µs]
Decode routes to decoder (e.g., CarTelemetry)
  ↓ [< 200 µs]
Decoder unpacks struct, validates with Pydantic
  ↓ [< 300 µs]
State mutations (CarState[i].speed = new_value)
  ↓ [Event published on internal bus]
Dashboard subscription receives event
  ↓ [Check if throttle window open (10–20 Hz)]
Serialize state diff to JSON
  ↓ [< 100 µs]
Queue on WebSocket send buffer
  ↓ [Next event loop iteration, ~100 µs]
Network transmit to browser (5–20 ms, varies)
  ↓
Browser receives JSON
  ↓ [< 1 ms]
React setState() / re-render
  ↓ [< 10 ms]
DOM reconciliation + paint
  ↓ [GPU render on next refresh cycle, ~16 ms @ 60 Hz]

Total: ~27–50 ms on LAN, ~16 ms rendering budget
(Acceptable for race engineering decisions, which are ~second-timescale)
```

### Path B: Agent Query

```
User asks: "How are my tyres?"
  ↓
Chat API sends question to LLM + tools
  ↓ [Next event loop]
LLM tool-use decision: call get_tyre_analysis()
  ↓
Tool server receives call
  ↓ [< 1 µs lookup]
Route to tool function
  ↓
Tool function reads CarState[player] and LapRecord[] in-process
  ↓ [< 100 µs]
Analytics run (tyre degradation model)
  ↓ [< 500 µs]
Return dict: {wear: 58%, rate: 0.08 s/lap, cliff: 9 laps}
  ↓
LLM receives tool result
  ↓ [2–6 seconds for LLM to generate answer]
Formatted response sent via WebSocket to dashboard chat
  ↓

Total: 2–6 s (LLM-bound, not pipeline-bound)
```

---

## Shared Processing Core

### Analytics Functions (Reused by Dashboard & Agent)

```python
# In src/bonito/analytics/

def get_tyre_degradation(
    car_state: CarState,
    lap_records: List[LapRecord],
    reference_pace: float,
) -> TyreAnalysis:
    """
    Pure function: no side effects, no I/O.
    Returns wear%, degradation rate (s/lap), projected cliff.

    Called by:
      1. Dashboard: render on tire panel (20 Hz refresh)
      2. Agent: answer user question via tool call
    """
    ...

def compare_strategies(
    fuel_burn_rate: float,
    tyre_degradation: Dict[Compound, float],
    current_lap: int,
    laps_remaining: int,
) -> List[StrategyOption]:
    """
    Deterministic strategy simulation.

    Called by:
      1. Dashboard: show pit window forecast (10 Hz)
      2. Agent: recommend pit timing (tool call)
    """
    ...
```

**Key principle:** These functions are **pure**—they read state but don't mutate it, perform no I/O, and have no dependencies on the caller (dashboard vs agent).

---

## Two Independent Entrypoints

### Entrypoint 1: Dashboard

```
bin/bonito serve --port 20777 --mode live
  ↓
Starts ingestion (UDP listener)
Starts state store
Starts analytics engine
Starts FastAPI server + WebSocket on :8000
  ↓
Client: open http://localhost:8000
  ↓
WebSocket handshake
  ↓
Subscribe to state updates (throttled)
  ↓
Receive JSON diffs every ~50–100 ms
  ↓
Render in browser
```

### Entrypoint 2: Agent (Tool Server)

```
from bonito.agent import start_agent_server
start_agent_server(port=8001)
  ↓
Loads live state store
Registers tool functions:
  - get_session_overview()
  - get_tyre_analysis()
  - compare_strategies()
  - query_session()
  ... etc
  ↓
Exposes on /api/v1/tools (gRPC or REST+JSON)
  ↓
LLM client calls tools:
  POST /api/v1/tools/get_tyre_analysis
  {car_index: 0}
  ↓
Tool server queries CarState[0] in-process
  ↓
Returns result to LLM
```

**Can run simultaneously or independently:**
- **Scenario A:** Both dashboard and agent running on same host, sharing state store
- **Scenario B:** Replay session recorded yesterday; run agent on recording without game running

---

## Architecture Principles

1. **Single Source of Truth:** Live state store is authoritative. All queries read from it.
2. **Pure Analytics:** Degradation, fuel, strategy models are pure functions. No shared mutable state.
3. **Independent Consumers:** Dashboard and agent subscribe independently; one's latency does not block the other.
4. **Offline Testability:** Recorded session can be replayed, state rebuilt deterministically. Everything is testable without the game.
5. **Throttled Updates:** Internal state can change at 60 Hz (packet rate), but external distribution (WebSocket, API) is throttled to 10–20 Hz for efficiency.

---

## Component Responsibilities

| Component | Latency Budget | Throughput | Caller |
|---|---|---|---|
| UDP listener | < 50 µs/packet | 100s packets/sec | Ingestion |
| Packet decoder | < 200 µs/packet | Per packet type | Dispatcher |
| State mutations | < 500 µs | Per update | Decoders |
| Analytics (pure functions) | < 1 ms | On demand | Dashboard, agent |
| WebSocket push | < 100 µs | Throttled 10–20 Hz | Broadcaster |
| API tool call | < 100 µs | Per question | LLM |
| Browser render | < 16 ms | 60 Hz (native) | GPU |
| LLM generation | 2–6 s | Per question | Agent |

---

## Latency Optimization Checklist

- [ ] Pre-allocate UDP receive buffers (avoid GC pause)
- [ ] Use `struct.unpack()` or `ctypes` for fast decoding
- [ ] Pydantic v2 with pre-compiled schemas (not on-the-fly validation)
- [ ] Reuse state objects; mutate in-place rather than creating new ones
- [ ] Dashboard throttle set to 10–20 Hz (not every packet)
- [ ] WebSocket uses binary frames if JSON overhead is measured as significant
- [ ] Agent tool calls are async; LLM blocking does not block state updates
- [ ] Profile each stage; log latency per packet

---

## Diagram: Processing Reuse

```
                ┌─────────────────────────────────────────┐
                │  Shared Processing Core                  │
                │  (Lives in src/bonito/analytics/)        │
                │                                          │
                │  - Tyre degradation model                │
                │  - Fuel burn model                       │
                │  - Pit-window calculation                │
                │  - Gap analysis                          │
                │  - Strategy simulation                   │
                │  - LapRecord queries                     │
                │                                          │
                │  Pure functions: (State) → (Results)    │
                └─────────────────────────────────────────┘
                                ↑
                    ┌───────────┴───────────┐
                    │                       │
        ┌───────────▼──────────┐  ┌────────▼──────────┐
        │   Dashboard Panel    │  │   Agent Tool Call │
        │                      │  │                   │
        │ 1. Poll state        │  │ 1. Receive query  │
        │ 2. Call analytics    │  │ 2. Call function  │
        │ 3. Render (10 Hz)    │  │ 3. Return result  │
        │ 4. Display on screen │  │ 4. Format for LLM │
        │                      │  │                   │
        │ Latency: 50–100 ms   │  │ Latency: < 1 ms   │
        └──────────────────────┘  └───────────────────┘
```

---

## Future: Multi-Process Deployment

If the system scales (multiple dashboards, high-frequency trading bot, etc.), the layers can be separated:

```
Process 1: Ingestion (UDP listener + state store) on port 20777
Process 2: API server (REST + WebSocket) on port 8000, connects to Process 1 state
Process 3: Agent server (tool calling) on port 8001, connects to Process 1 state
Process 4: Dashboard frontend (browser) on port 3000
...

Communication via:
  - Shared memory (mmap) for ultra-low-latency state sync
  - gRPC for inter-process tool calls
  - Or distributed tracing with OpenTelemetry for visibility
```

This keeps each process's concern separate while maintaining determinism and testability.
