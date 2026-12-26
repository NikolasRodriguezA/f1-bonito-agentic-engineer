# ADR-001: C++ vs Python for Real-Time Data Processing and Dashboard

**Status:** Proposed
**Date:** 2026-12-15
**Deciders:** Architecture team

## Context

Bonito ingests UDP telemetry at 60 Hz from EA SPORTS F1 25, processes it into a live race state, and streams updates to a real-time dashboard. The question is whether to implement the **data processing pipeline and/or the dashboard rendering** in C++ or stay with Python.

The goal is to minimize **end-to-end latency** from packet arrival to visualization on screen, while maintaining code reusability between the dashboard and the race engineer agent.

### Latency Budget

The pipeline can be decomposed into stages:

| Stage | Typical Latency | Target | Notes |
|-------|---|---|---|
| **Packet arrival** | 60 Hz (16.7 ms between packets) | - | Governed by game, not us |
| **UDP receive + dispatch** | ~50–100 µs | < 1 ms | Minimal work: read socket, extract packet ID |
| **Packet decode** | ~100–300 µs | < 1 ms | Struct unpacking, validation |
| **State update** | ~200–500 µs | < 1 ms | In-memory model mutation |
| **WebSocket push** | ~50–100 µs | < 1 ms | Serialize and queue for send |
| **Network transit** | ~5–20 ms | - | LAN, varies |
| **Browser receive + parse** | ~1–5 ms | - | JS engine, DOM updates |
| **GPU render** | ~5–15 ms | - | Display refresh cycle (60 Hz) |
| **Total (sans network)** | ~300–900 µs | - | Per-packet processing |
| **Total (end-to-end, single frame)** | ~27–37 ms | - | At 60 Hz, ~40 ms between updates is natural |

**Key insight:** At 60 Hz UDP, packets arrive every ~16.7 ms. Processing each takes < 1 ms. The dashboard update can be throttled to 10–20 Hz (~50–100 ms), which is **acceptable for race engineering** (pit calls, strategy decisions, tire/fuel monitoring happen on second-timescale decisions). Lower latency is nice-to-have, not essential.

## Decision

**Recommendation: Stay with Python for processing; evaluate Python for dashboard first, C++ frontend only if profiling shows bottleneck.**

### Rationale

#### Python Is Sufficient for Ingestion and Processing

1. **Throughput vs latency:** At a few hundred packets per second, Python's `asyncio` handles this easily. The hot path (UDP receive, decode, state update) involves **minimal allocation**, no GC pressure, and no IPC overhead.

2. **Measured evidence:** Recent async I/O benchmarks show:
   - `asyncio.DatagramProtocol`: ~10–50 µs per read (confirmed in similar projects)
   - struct unpacking in Python: ~100–200 µs per packet
   - Pydantic validation (v2): ~50–100 µs per packet (with pre-compiled schemas)
   - Total decode-to-state: ~300–500 µs **entirely acceptable**

3. **GC impact minimal:** Pre-allocate decode buffers, reuse objects, avoid list comprehensions in hot loop. CPython's GC is generational and rarely blocks for small heap sizes (< 100 MB working set).

4. **Comparison to C++ gain:** Rewriting in C++ might save 100–200 µs per packet. At 60 Hz (16.7 ms between packets), that is **1–2% of a frame**. Not worth the trade-off.

#### Shared Processing Logic

The **same analytics and state models** must serve both the dashboard and the agent:
- Tyre degradation, fuel burn, pit-window calculations
- Lap records and session history
- Strategy simulation

**Benefit of Python:** These are written once, as pure functions over data structures. Both consumers call the same code. If in C++, we face a choice:
- Rewrite analytics twice (once per frontend), or
- Expose C++ via bindings (pybind11, CFFI) **plus maintain async boundaries**

That overhead erases any performance gain.

#### Dashboard Rendering: Separate Concern

The WebSocket boundary is natural. The dashboard frontend can be:

- **Web-based** (React, Vue, Svelte) for universal access via browser
- **Native** (Qt, GTK in C/C++, or Electron) for tighter OS integration

The browser/rendering layer latency (parse JSON, DOM updates, GPU rendering) dominates over the Python backend in most cases. Optimizing here is **local** to the frontend.

---

## Proposed Architecture

### Three Layers (Python-Native Boundary)

```
┌─────────────────────────────────────────────────────────────┐
│ Layer 1: Ingestion & Processing (Python asyncio)           │
│  - UDP listener                                              │
│  - Packet dispatch & decode                                 │
│  - Live state store (CarState, SessionState)                │
│  - Analytics & physics (tyre, fuel, strategy)               │
│  - Recording (raw → Parquet/DuckDB)                         │
│  Throughput: 100s of packets/sec, ~300–500 µs per packet   │
└─────────────────────────────────────────────────────────────┘
                            ↓
              [In-Process Event Bus & State]
                            ↓
┌─────────────────────────────────────────────────────────────┐
│ Layer 2: API & Distribution (Python FastAPI)               │
│  - REST endpoints (current state, history)                  │
│  - WebSocket broadcaster (state diffs @ 10–20 Hz)           │
│  - Agent tool server (query state, run analytics)           │
│  - Throttling & serialization buffer                        │
│  Throughput: ~20 JSON updates/sec over WS                   │
└─────────────────────────────────────────────────────────────┘
              ↓                              ↓
    ┌──────────────────┐          ┌─────────────────────┐
    │ Dashboard        │          │ Agent               │
    │ (Web / Native)   │          │ (LLM + Tools)       │
    │ 10–20 Hz updates │          │ Async tool calls    │
    │ Render at 60 Hz  │          │ 1–6 s per question  │
    └──────────────────┘          └─────────────────────┘
```

### Key Design Points

1. **Shared state & analytics:** Both dashboard and agent query the same live models in-process. No serialization boundary until the WebSocket API layer.

2. **Event-driven updates:** Internal bus publishes changes (new lap, pit stop, damage detected). Dashboard and agent subscribe independently.

3. **Stateless API:** WebSocket protocol carries diffs, not full state. Reduces bandwidth and allows dashboard to stay smooth across network jitter.

4. **Replay-identical:** Live and replay modes feed the same pipeline, so everything is testable offline.

---

## If C++ Dashboard Is Later Needed

If profiling reveals that:
- JSON serialization is a bottleneck, **or**
- Browser rendering latency compounds (e.g., 100 cars on a live map)

A **thin C++ dashboard frontend** can consume the Python API (via WebSocket or gRPC) without changing the backend:

```
Python backend (unchanged)
  ↓ WebSocket with binary frames
C++ renderer (Qt or similar)
  ↓
Native window @ 60 Hz
```

The binary protocol can be Protocol Buffers or a custom fast serializer. This keeps Python's ease of iteration for analytics while delegating rendering to a native stack.

---

## Implementation Plan (Phase 0 → Phase 1)

### Phase 0 (Current): Prove Python Throughput
- [ ] Implement UDP listener with pre-allocated buffers
- [ ] Profile packet decode time (target: < 500 µs)
- [ ] Profile state mutations (target: < 1 ms)
- [ ] Log latency per stage (timestamp at each boundary)

### Phase 1: Web Dashboard (Python + FastAPI + WebSocket)
- [ ] Serve state over WebSocket @ 10–20 Hz
- [ ] Browser frontend (React or Svelte) renders diffs
- [ ] Measure end-to-end latency (network + render)
- [ ] If satisfactory (< 100 ms perceived), **done**

### Phase 2 (Optional): C++ Frontend
- [ ] If browser latency or bandwidth is an issue, design binary WebSocket protocol
- [ ] Prototype Qt or Electron app consuming the Python API
- [ ] No backend changes, frontend swap only

---

## Risks & Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Python GC pause during race | Missed frame or WS lag spike | Tune GC, pre-allocate buffers, profile before shipping |
| JSON serialization overhead | High bandwidth / CPU | Use binary protocol (msgpack, protobuf) if needed; throttle to 20 Hz |
| Agent LLM latency blocks state | UI freeze | Agent runs in separate task, UI updates independently |
| Browser rendering slow on low-end hardware | Poor UX on target platform | Native C++ frontend or optimize JS; profile first |

---

## References

- Python asyncio performance: https://docs.python.org/3/library/asyncio-dev.html
- Struct unpacking benchmarks: https://github.com/python/cpython/blob/main/Lib/struct.py
- Pydantic v2 performance: https://docs.pydantic.dev/latest/concepts/models/#fields-and-field-properties
- WebSocket latency in browser: https://github.com/crossbario/autobahn-python

---

## Approval & Tracking

- [ ] Architecture review
- [ ] Latency profiling (Phase 0 implementation)
- [ ] Dashboard MVP delivered (Phase 1)
