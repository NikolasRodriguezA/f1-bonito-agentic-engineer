# Bonito 🏎️

> **An AI race engineer for EA SPORTS F1 25.**
> Bonito listens to the game's live UDP telemetry, turns raw packets into a real-time picture of the race, and, as it grows, reasons over that data to call strategy and answer questions the way a real pit wall would.

![status](https://img.shields.io/badge/status-early%20development-orange)
![python](https://img.shields.io/badge/python-3.12%2B-blue)
![game](https://img.shields.io/badge/EA%20SPORTS-F1%2025-red)
![license](https://img.shields.io/badge/license-MIT-green)

---

## Table of contents

1. [Why Bonito](#why-bonito)
2. [What it does](#what-it-does)
3. [System architecture](#system-architecture)
4. [Telemetry ingestion: the UDP layer](#telemetry-ingestion-the-udp-layer)
5. [State model and data engineering](#state-model-and-data-engineering)
6. [Real-time dashboard](#real-time-dashboard)
7. [Race analytics and physics](#race-analytics-and-physics)
8. [The agent: strategy and Q&A](#the-agent-strategy-and-qa)
9. [Evaluation and observability](#evaluation-and-observability)
10. [Tech stack](#tech-stack)
11. [Repository layout](#repository-layout)
12. [Getting started](#getting-started)
13. [Roadmap](#roadmap)
14. [Building in public](#building-in-public)
15. [Acknowledgements and disclaimer](#acknowledgements-and-disclaimer)

---

## Why Bonito

In real Formula 1, a race engineer sits between hundreds of telemetry channels and a driver who has a fraction of a second to process anything. The engineer's job is to **compress data into decisions**: *box this lap*, *lift and coast in sector 3*, *the gap to the car behind is shrinking by 0.3 s per lap*.

Bonito recreates that role for the F1 25 game. The name is a nod to Peter "Bono" Bonnington, Lewis Hamilton's long-time race engineer.

The project has three goals:

- **Be useful on track:** help me drive faster and make better strategy calls.
- **Be a serious engineering exercise:** real-time data pipelines, applied vehicle physics, statistical modelling, and production-grade AI engineering (tool-calling agents, RAG, evals, observability).
- **Be built in public:** every milestone is documented and shared.

---

## What it does

| Capability | Description | Status |
|---|---|---|
| **Live telemetry ingestion** | Async UDP listener that decodes all F1 25 packet types into typed models | 🚧 In progress |
| **Real-time dashboard** | Live view of timing, gaps, tyres, fuel, ERS, damage and car inputs | 🚧 In progress |
| **Session recording and replay** | Persist raw packets and replay them at any speed for development and analysis | 📋 Planned |
| **Race analytics** | Tyre degradation, fuel-corrected pace, pit-window and undercut models | 📋 Planned |
| **Strategy engine** | Deterministic simulations that rank strategy options with expected time loss | 📋 Planned |
| **Conversational race engineer** | LLM agent that answers questions with tool calls over live and historical data | 📋 Planned |
| **Proactive radio calls** | Event-driven alerts ("Box box", "Rear-left at 70% wear") | 📋 Planned |
| **Real-world F1 data** | Extend to official F1 timing and telemetry via FastF1 | 🔭 Future |

---

## System architecture

The game runs on a gaming PC. Bonito runs on a separate machine (a Mac) on the same local network, so analysis and LLM calls never compete with the game for CPU or GPU.

```mermaid
flowchart LR
    subgraph PC["Gaming PC"]
        GAME["EA SPORTS F1 25<br/>UDP telemetry @ 60 Hz"]
    end

    subgraph MAC["Bonito host (Mac)"]
        direction TB
        RX["UDP Receiver<br/>(asyncio DatagramProtocol)"]
        DEC["Packet Decoder<br/>(header dispatch + struct parsing)"]
        BUS["Event Bus<br/>(in-process pub/sub)"]
        STATE["Live Race State<br/>(per-car, per-lap aggregates)"]
        REC["Recorder<br/>(raw packets → Parquet / DuckDB)"]
        ANA["Analytics & Physics<br/>(degradation, fuel, pit windows)"]
        API["FastAPI<br/>(REST + WebSocket)"]
        AGENT["Race Engineer Agent<br/>(LLM + tools + RAG)"]
        MCP["MCP Server<br/>(tools exposed to any MCP client)"]
    end

    UI["Real-time Dashboard<br/>(browser)"]

    GAME -- "UDP :20777" --> RX --> DEC --> BUS
    BUS --> STATE
    BUS --> REC
    STATE --> ANA
    STATE --> API
    ANA --> API
    API -- "WebSocket ~10–20 Hz" --> UI
    AGENT <--> STATE
    AGENT <--> ANA
    AGENT <--> REC
    MCP <--> AGENT
    UI <-- "chat" --> API
```

### Design principles

- **Ingestion never blocks.** The UDP receiver only decodes and publishes. Anything slow (disk writes, analytics, LLM calls) runs downstream on its own task or worker.
- **Raw data is the source of truth.** Every packet is recorded as received. Derived state can always be rebuilt by replaying the raw stream, which makes the whole system testable without the game running.
- **Deterministic first, LLM second.** Numbers such as gaps, wear and pit-loss come from code. The LLM's job is to choose the right tools, combine results and explain them, not to do arithmetic.
- **Same interfaces for live and replay.** The dashboard and agent cannot tell whether they are reading a live session or a recorded one.

---

## Telemetry ingestion: the UDP layer

F1 25 broadcasts telemetry as **little-endian, packed C structs** over UDP. Every packet starts with a common header that identifies its type, the session and the frame it belongs to.

### Packet header

| Field | Type | Purpose |
|---|---|---|
| `packetFormat` | `uint16` | Spec version (`2025`) |
| `gameYear` | `uint8` | Last two digits of the game year (`25`) |
| `gameMajorVersion` / `gameMinorVersion` | `uint8` | Game build |
| `packetVersion` | `uint8` | Version of this packet type |
| `packetId` | `uint8` | Packet type, used for dispatch |
| `sessionUID` | `uint64` | Unique session identifier |
| `sessionTime` | `float` | Session timestamp (s) |
| `frameIdentifier` | `uint32` | Frame the data was produced on |
| `overallFrameIdentifier` | `uint32` | Monotonic frame counter (does not reset on flashbacks) |
| `playerCarIndex` | `uint8` | Index of the player's car in the car arrays |
| `secondaryPlayerCarIndex` | `uint8` | Second player in split-screen (255 if none) |

### Packet types

| ID | Packet | Typical use in Bonito |
|---|---|---|
| 0 | Motion | World position, g-forces, track map |
| 1 | Session | Track, weather, forecast, safety car, pit-window info |
| 2 | Lap Data | Lap and sector times, positions, gaps, pit status |
| 3 | Event | Discrete events: fastest lap, penalties, overtakes, DRS, flags |
| 4 | Participants | Driver names, teams, race numbers |
| 5 | Car Setups | Wing, differential, suspension, tyre pressures |
| 6 | Car Telemetry | Speed, throttle, brake, steering, gear, RPM, temperatures |
| 7 | Car Status | Fuel, ERS, tyre compound and age, DRS availability |
| 8 | Final Classification | End-of-session results |
| 9 | Lobby Info | Multiplayer lobby |
| 10 | Car Damage | Tyre wear, wing and floor damage, component wear |
| 11 | Session History | Per-car lap and sector history |
| 12 | Tyre Sets | Available tyre sets and their life |
| 13 | Motion Ex | Extended player physics: wheel slip, suspension, loads |
| 14 | Time Trial | Time-trial reference data |
| 15 | Lap Positions | Position of each car on every lap |

> The official spec published by EA/Codemasters is the reference for exact struct layouts. Bonito's decoders are validated against it with fixture-based unit tests.

### Decoding strategy

- Each packet type has a **declarative struct definition** (`struct` format strings or `ctypes.LittleEndianStructure`) mapped to a **Pydantic / dataclass model**.
- A **dispatcher** reads only the header first (`packetId`) and routes the payload to the right decoder. Unknown or malformed packets are counted and dropped, never raised.
- Arrays of 22 cars are decoded once into columnar form (e.g. NumPy arrays) so that downstream analytics stay vectorised.
- **Flashbacks** are handled through `overallFrameIdentifier` vs `frameIdentifier`: when session time goes backwards, the state store rolls back the affected laps.

### Throughput and latency budget

At a 60 Hz send rate, the high-frequency packets (Motion, Lap Data, Car Telemetry, Car Status) together with the lower-frequency ones add up to **a few hundred packets per second**. Python handles this easily, provided the hot path stays allocation-light.

| Stage | Target |
|---|---|
| Decode one packet | < 50 µs |
| Packet → state update | < 1 ms |
| State → dashboard (WebSocket push, throttled) | 50–100 ms |
| Question → agent answer | 2–6 s (LLM-bound) |

---

## State model and data engineering

### Live race state

An in-memory store that holds the **current truth** of the session:

- `SessionState`: track, weather, forecast, safety-car status, total laps
- `CarState[22]`: position, gaps, current lap and sector, tyres, fuel, ERS, damage, pit status
- `LapRecord`: one row per car per completed lap, with sector times, compound, tyre age, fuel at lap start, pit flags and track status

`LapRecord` is the main analytical table. Almost every strategy question reduces to a query over it.

### Recording and replay

```
raw packets ──► append-only binary log (.bin + index)
            └─► periodic flush to Parquet (one table per packet type)
                         │
                         ▼
                      DuckDB  ◄── analytics, agent tools, notebooks
```

- **Raw log:** exact bytes plus receive timestamp. Used for replay at 1×, 10× or as fast as possible.
- **Parquet:** columnar, partitioned by `sessionUID` and packet type. Cheap to store and fast to scan.
- **DuckDB:** an embedded SQL engine over the Parquet files. No server is needed, and the agent can run SQL as a tool.

A `replay` CLI feeds a recorded session back through the same pipeline. This allows development of the dashboard and agent on the Mac **without the game running**, and makes every bug reproducible.

---

## Real-time dashboard

The first milestone. A browser-based view that updates live while I drive.

**Planned panels**

- **Timing tower:** position, driver, gap to leader, interval, last lap, tyre compound and age, pit stops
- **Player car:** speed, gear, RPM, throttle and brake traces, steering
- **Tyres:** wear, surface and inner temperature, pressure for each corner
- **Energy:** fuel remaining vs fuel needed to finish, ERS store and deploy mode
- **Damage:** front wing, floor, diffuser, sidepods, engine component wear
- **Track map:** live car positions from motion data
- **Lap chart:** lap-time evolution per driver, highlighting pit laps and safety-car periods
- **Session info:** weather now and forecast, safety-car status, laps remaining

**Delivery model**

- The backend keeps the latest state and pushes **diffs** over WebSocket at a throttled rate (10–20 Hz), independently of the 60 Hz ingest rate.
- Telemetry traces use a ring buffer (last N seconds) so charts stay smooth without unbounded memory.

---

## Race analytics and physics

This is where data science and vehicle dynamics come in. Every model is a pure function over `LapRecord` and live state, so it is unit-testable and usable by both the dashboard and the agent.

### Tyre degradation

Lap time is modelled as a function of tyre age, compound and fuel load:

```
t_lap(n) = t_base + Δ_compound + k_deg(compound) · age(n) + k_fuel · fuel(n) + ε
```

- `k_fuel` corrects for the car getting lighter (roughly a few hundredths of a second per kg).
- `k_deg` is estimated per compound and per stint with robust regression, excluding in- and out-laps, safety-car laps and traffic-affected laps.
- Output: **fuel-corrected degradation rate** (s/lap) and projected lap time for the next N laps.

### Fuel model

- Fuel burn per lap from the rolling median of consumed fuel.
- **Fuel delta to finish** = fuel in tank − (burn rate × laps remaining). A negative value triggers lift-and-coast advice.

### Pit stop and strategy

- **Pit loss** per track, measured from in-lap and out-lap deltas against the stint's reference pace.
- **Undercut / overcut model:** compares projected cumulative race time for "pit now" vs "pit in k laps" for the player and for rivals within the pit-loss window.
- **Strategy simulation:** enumerate feasible strategies (one-stop, two-stop, compound sequences that satisfy the rules) and simulate total race time with the degradation and fuel models. Safety-car probability can be added as a Monte Carlo layer.

### Driving analysis

- Corner-by-corner comparison of braking point, minimum speed and throttle application against the player's best lap.
- Traction and lock-up detection from wheel-slip data in Motion Ex packets.

---

## The agent: strategy and Q&A

Bonito's agent is a **tool-calling LLM** that acts as the race engineer. It never invents numbers: it calls tools that read live state, query history or run the strategy models, then explains the result in plain language.

### Example interactions

> **Me:** How are my tyres?
> **Bonito:** Mediums are 14 laps old. Rear-left is the limiting tyre at 58% wear, and pace is dropping about 0.08 s per lap after fuel correction. At this rate you reach the cliff in roughly 9 laps.

> **Me:** Can I undercut Leclerc?
> **Bonito:** He is 1.9 s ahead, and pit loss here is about 21 s. A fresh set of hards should be roughly 1.3 s per lap faster than his 20-lap-old mediums. Pitting this lap, you'd come out ahead if he stays out 2 more laps. Recommend boxing now.

> **Me:** Do I have enough fuel?
> **Bonito:** You are +0.4 laps of fuel to the finish. No lift-and-coast needed, but avoid rich mode for more than 2 laps.

### Tools (first iteration)

| Tool | Returns |
|---|---|
| `get_session_overview()` | Track, weather, laps remaining, safety-car status |
| `get_car_state(driver)` | Live state of any car |
| `get_gaps(driver, window)` | Gap evolution to cars ahead and behind |
| `get_tyre_analysis(driver)` | Wear, temperatures, degradation rate, projected cliff |
| `get_fuel_analysis()` | Burn rate and fuel delta to finish |
| `simulate_pit_stop(lap, compound)` | Projected position and gap after a stop |
| `compare_strategies(options)` | Ranked strategies with expected total race time |
| `query_session(sql)` | Read-only SQL over DuckDB for ad-hoc questions |

### Retrieval (RAG)

Some questions need knowledge, not telemetry: sporting regulations, track characteristics, tyre allocation rules, or what happened in my previous sessions at the same track. A retrieval layer will index:

- Track notes (corners, overtaking zones, typical pit loss, DRS zones)
- Regulation excerpts relevant to the game (tyre rules, penalties)
- Summaries of my own past sessions, generated after each race

### Proactive mode

Instead of waiting for questions, a rules layer watches the event bus and triggers the agent on key moments: pit window opens, rival pits, weather change in the forecast, damage detected, fuel delta goes negative. The agent decides whether the moment deserves a radio call. Text-to-speech output is planned so calls can be heard while driving.

### MCP server

All tools are also exposed through a **Model Context Protocol server**, so any MCP client (for example Claude Desktop or Claude Code) can query a live or recorded session directly.

---

## Evaluation and observability

An agent that gives wrong strategy calls is worse than no agent. Evaluation is part of the design from day one.

- **Unit tests for the decoders**, using captured packet fixtures.
- **Golden sessions:** recorded races with known ground truth (actual pit laps, actual outcomes) to backtest the strategy models.
- **Agent evals:** a dataset of questions with expected tool calls and reference answers, scored for tool selection, numerical faithfulness (does the answer match what the tools returned?) and usefulness.
- **Tracing:** every agent turn is traced (prompt, tool calls, latency, tokens, cost) with Langfuse or a similar tool.
- **Pipeline metrics:** packets per second, dropped packets, decode latency and WebSocket lag shown on a debug panel.

---

## Tech stack

| Layer | Choice | Why |
|---|---|---|
| Language | Python 3.12+ | Data and AI ecosystem; `asyncio` is enough for this throughput |
| Ingestion | `asyncio` UDP + `struct` / `ctypes` | Zero dependencies, predictable performance |
| Models | Pydantic v2 / dataclasses | Typed, validated packet and state models |
| Numerics | NumPy, pandas / Polars | Vectorised per-car computations |
| Storage | Parquet + DuckDB | Embedded, columnar, SQL-queryable |
| API | FastAPI (REST + WebSocket) | Async-native, simple to stream state |
| Dashboard | Web frontend over WebSocket (framework to be decided) | Real-time updates without page reloads |
| Agent | LLM with native tool calling | Strategy and Q&A over deterministic tools |
| Retrieval | Vector index over track and regulation notes | Domain knowledge the telemetry does not contain |
| Interop | MCP server | Use Bonito's tools from any MCP client |
| Observability | Langfuse (or similar) + structured logging | Traces, costs and evals |
| Tooling | `uv`, `ruff`, `pytest`, `pre-commit`, Docker | Reproducible environment and CI |

> The stack will evolve. Decisions and their trade-offs are recorded as ADRs in `docs/adr/`.

---

## Repository layout

```
bonito/
├── src/bonito/
│   ├── ingestion/        # UDP receiver, header dispatch, packet decoders
│   │   └── packets/      # one module per packet type
│   ├── state/            # live race state, lap records, flashback handling
│   ├── storage/          # raw log, Parquet writer, DuckDB access
│   ├── analytics/        # degradation, fuel, pit loss, strategy simulation
│   ├── api/              # FastAPI app, WebSocket broadcaster
│   ├── agent/            # LLM orchestration, tools, prompts, RAG
│   ├── mcp/              # MCP server exposing agent tools
│   └── cli.py            # listen | record | replay | serve
├── dashboard/            # frontend
├── data/
│   ├── sessions/         # recorded sessions (git-ignored)
│   └── knowledge/        # track notes and regulation excerpts for RAG
├── tests/
│   ├── fixtures/         # captured packets
│   └── evals/            # agent evaluation datasets
├── notebooks/            # exploratory analysis
├── docs/
│   ├── adr/              # architecture decision records
│   └── posts/            # build-in-public write-ups
├── pyproject.toml
└── README.md
```

---

## Getting started

> ⚠️ Early development. Commands below describe the target workflow and will be updated as the code lands.

### 1. Configure the game (on the gaming PC)

In **F1 25 → Settings → Telemetry Settings**:

| Setting | Value |
|---|---|
| UDP Telemetry | On |
| UDP Broadcast Mode | Off |
| UDP IP Address | Local IP of the Bonito host (e.g. `192.168.1.50`) |
| UDP Port | `20777` |
| UDP Send Rate | `60 Hz` (lower if the network struggles) |
| UDP Format | `2025` |
| Your Telemetry | Public (to receive full data for the player car) |

Make sure both machines are on the same network and that the host's firewall allows inbound UDP on port 20777.

### 2. Run Bonito (on the host)

```bash
git clone https://github.com/<your-user>/bonito.git
cd bonito
uv sync

# Check that packets arrive and decode
uv run bonito listen --port 20777

# Record a session to disk
uv run bonito record --port 20777 --out data/sessions/

# Serve the dashboard (live)
uv run bonito serve --port 20777

# Serve the dashboard from a recording (no game needed)
uv run bonito replay data/sessions/<session>.bin --speed 1.0
```

Open `http://localhost:8000` to see the dashboard.

---

## Roadmap

### Phase 0: Foundations
- [ ] Repository, tooling (`uv`, `ruff`, `pytest`, pre-commit, CI)
- [ ] UDP listener and header decoding
- [ ] Decoders for Session, Lap Data, Car Telemetry, Car Status, Participants, Event
- [ ] Packet capture to fixtures and decoder unit tests

### Phase 1: Real-time dashboard *(first milestone)*
- [ ] Live race state store
- [ ] FastAPI + WebSocket broadcaster
- [ ] Timing tower, player car, tyres and fuel panels
- [ ] Session recording and replay CLI

### Phase 2: Analytics
- [ ] Remaining decoders (Damage, Motion, Motion Ex, Session History, Tyre Sets, Lap Positions)
- [ ] Lap record table in DuckDB
- [ ] Tyre degradation and fuel models
- [ ] Pit loss and undercut model
- [ ] Track map and lap chart panels

### Phase 3: Race engineer agent
- [ ] Tool layer over state and analytics
- [ ] Chat in the dashboard
- [ ] Strategy simulation tool
- [ ] Agent eval dataset and tracing
- [ ] RAG over track notes and regulations
- [ ] MCP server

### Phase 4: Proactive engineer
- [ ] Event-driven triggers and radio calls
- [ ] Text-to-speech output
- [ ] Post-session debrief generation

### Phase 5: Real Formula 1
- [ ] Ingest official F1 data via FastF1
- [ ] Same tools and agent over real races

---

## Building in public

This project is documented as it is built. Each milestone comes with a write-up covering the problem, the design decisions, what broke and what I learned.

| # | Topic | Link |
|---|---|---|
| 1 | Why I'm building an AI race engineer for F1 25 | *coming soon* |
| 2 | Decoding a 60 Hz UDP telemetry stream in Python | *coming soon* |
| 3 | A real-time race dashboard over WebSockets | *coming soon* |
| 4 | Modelling tyre degradation from game telemetry | *coming soon* |
| 5 | Giving an LLM a pit wall: tool design for a race engineer agent | *coming soon* |
| 6 | Evaluating an agent that makes strategy calls | *coming soon* |

Follow along on [LinkedIn](https://www.linkedin.com/in/<your-profile>).

---

## Acknowledgements and disclaimer

- Telemetry format based on the UDP specification published by EA / Codemasters for F1 25.
- Inspired by the work of real F1 race engineers and by the open-source F1 data community.

Bonito is an independent, non-commercial hobby project. It is not affiliated with, endorsed by or connected to Formula 1, the FIA, Electronic Arts or Codemasters. F1, FORMULA 1 and related marks are trademarks of Formula One Licensing B.V.

---

## License

MIT. See [`LICENSE`](LICENSE).
