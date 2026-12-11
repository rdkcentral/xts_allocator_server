<!--
Copyright 2026 RDK Management

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.

SPDX-License-Identifier: Apache-2.0
-->
<!-- Source of the wiki page "How the allocator works". Edit it here; the wiki copy is overwritten. -->

# How the allocator works

The XTS allocator lends test devices to people and automation. It knows which devices sit in which rack slot, who holds each one and until when, and which test is running on it. It is one Sanic HTTP service on port 5000 with one database (SQLite by default, PostgreSQL by configuration). Any HTTP client can use it; people normally reach it through `xts`, using the `allocator.xts` file the server publishes.

Planned work is marked **Planned** and links its GitHub issue. Everything else describes the code on the `develop` branch once [PR #31 Land Phase 1-3](https://github.com/rdkcentral/xts_allocator_server/pull/31) has merged. Full request and response schemas are in [design/endpoints.md](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/endpoints.md); the code-level tour is [design/architecture.md](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/architecture.md); how the allocator feeds RAFT is [design/raft_integration.md](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/raft_integration.md).

## The big picture of testing

Where this fits among everything that runs a test. The highlighted box is the allocator, which books the device every test runs on; dashed parts are planned.

```mermaid
flowchart LR
  subgraph who["Who runs tests"]
    direction TB
    dev(["Developer<br/>L1 to L4, before commit"])
    lrm(["Layer Release Manager<br/>L5, at the wall gate"])
    ci(["CI job"])
    agent(["AI agent<br/>over MCP, xts_core #84"])
  end
  xts["xts<br/>one command runner<br/>for every framework"]
  subgraph host["Test host"]
    raft["ut-raft + python_raft<br/>drive the suite menu,<br/>rack config, consoles"]
  end
  alloc["XTS allocator<br/>books a device,<br/>gives it back"]
  subgraph box["Device: real in a rack, or vDevice (xts_allocator_server #42)"]
    direction TB
    suite["Suite binary<br/>ut-core + ut-control"]
    brick["Brick under test"]
    suite --> brick
  end
  results[("Results<br/>one file, ut-core #273")]
  dev --> xts
  lrm --> xts
  ci --> xts
  agent -.-> xts
  xts -->|"book, release"| alloc
  alloc -->|"slot"| box
  xts -->|"run suites"| raft
  raft -->|"console"| suite
  suite -.-> results
  classDef planned stroke-dasharray: 6 4,stroke:#888,color:#555
  classDef here fill:#fff3b0,stroke:#b8860b,stroke-width:3px
  class agent,results planned
  class alloc here
```

## Context

```mermaid
flowchart TB
  person["Engineer<br/>xts allocator ..."]
  agent["AI agent<br/>xts over MCP<br/>(planned)"]
  cli["bin/allocator<br/>stdlib CLI"]
  raft["RAFT, python_raft<br/>config exports"]
  web["Browser<br/>/ and /dashboard"]
  subgraph srv["Allocator server (Sanic, port 5000)"]
    xtsfile["/allocator.xts"]
    api["REST API<br/>JWT auth, rate limits"]
    bg["Expiry checker<br/>every 60 s"]
  end
  db[("SQLite or<br/>PostgreSQL")]
  peers["Other allocators<br/>(federation)"]
  person -. "xts alias add" .-> xtsfile
  person --> api
  agent -.-> api
  cli --> api
  raft --> api
  web --> api
  api --> db
  bg --> db
  api <--> peers
  classDef planned stroke-dasharray: 6 4,fill:#f6f6f6,color:#555
  class agent planned
```

A background task inside the same process checks leases and running tests every 60 seconds ([expiry-checker](#expiry-checker)). Other allocators can be registered with this one so a single server can list every device ([federation](#federation)).

## Data model

```mermaid
erDiagram
  direction LR
  RACK ||--o{ DEVICE : "holds slots"
  DEVICE ||--o{ ALLOCATION_HISTORY : "one per booking"
  DEVICE ||--o{ TEST_EXECUTION : "runs"
  ALLOCATION_HISTORY ||--o{ TEST_EXECUTION : "counts"
  RACK {
    int id
    string name
  }
  DEVICE {
    int id
    string slot_name
    string platform
    string state
    string owner_email
    string allocation_type
    datetime allocation_expiry
  }
  ALLOCATION_HISTORY {
    string email
    datetime start_time
    datetime end_time
  }
  TEST_EXECUTION {
    string test_name
    int max_duration
    datetime last_heartbeat
    int heartbeat_timeout
    string status
  }
```

A **rack** is a physical rack, named uniquely (for example `190.02`). A **device** is one slot in a rack: the slot name is unique within its rack, and the device's numeric `id` is the "slot id" every API call uses. Racks are created on demand: `POST /add_slot` with a `rackName` that does not exist yet creates the rack.

Each device also carries its make, model, network addresses, `control_uris` (video, remote, power) and `external_equipment` as JSON.

The **target_id** names a device by where it is: `platform@rack/slot`, for example `Cisco@TestRack1/Slot1`. It is built from the device's platform, rack name and slot name on every response (platform `unknown` when unset); it is not stored. Allocation accepts three forms:

| Form | Example | What the server picks |
|---|---|---|
| `platform@rack/slot` | `Cisco@TestRack1/Slot1` | That slot if it is free and the platform matches; otherwise any free device of that platform |
| `rack/slot` | `TestRack1/Slot1` | That slot if it is free |
| `platform` | `Cisco` | The first free device of that platform |

## Device states

```mermaid
stateDiagram-v2
  direction LR
  [*] --> free
  free --> allocated : allocate_slot / allocate_permanent
  allocated --> free : deallocate_slot
  allocated --> testing : start_test
  testing --> allocated : end_test
  testing --> resetting : test hung or over max_duration
  allocated --> resetting : lease expired
  allocated --> busy : admin
  busy --> allocated : admin
  busy --> resetting : admin
  resetting --> free : admin
  free --> maintenance : admin
  maintenance --> free : admin
  free --> offline : admin
  offline --> free : admin
```

The state machine in `state_machine.py` holds seven states. Every state change goes through one function that refuses a move the table below does not allow (HTTP 400). Entering `free` or `resetting` clears the owner and the lease expiry.

| From | Allowed next states |
|---|---|
| free | allocated, maintenance, offline |
| allocated | free, testing, busy, resetting, maintenance, offline |
| testing | allocated, resetting, offline |
| busy | allocated, resetting, offline |
| resetting | free, maintenance, offline |
| maintenance | free, offline |
| offline | free, maintenance |

Only four things move a device on their own: allocation (`free` to `allocated`), release (`allocated` to `free`), `start_test` and `end_test` (`allocated` and `testing`), and the expiry checker (to `resetting`). Every other move, including `resetting` back to `free`, is an admin call to `POST /change_device_state` (`xts allocator set_state`). A device in `testing` cannot be released: end the test first.

## Allocation and leases

A **temporary** allocation comes from `POST /allocate_slot` with a duration of 1 minute to 1 week (`30m`, `2h`, `1.5h`, or a plain number of minutes). The lease expires at request time plus the duration. Without a duration the allocation is still marked temporary but has no expiry, so it never lapses.

A **permanent** allocation comes from `POST /allocate_permanent` with a device id. It has no expiry and is meant for desk boxes. This route takes no token today.

A **borrow** (`POST /borrow_slot`) lets someone use a device another person holds, for 4 hours by default, while it is not testing. The original owner and lease are kept and restored by `POST /return_borrowed_slot`.

Each allocation opens an `AllocationHistory` row; release closes it. Release (`POST /deallocate_slot`) succeeds only when the `user.email` in the request matches the device's owner (otherwise 403).

The owner recorded is the `user.email` in the request body, not the identity in the token.

### Expiry checker

```mermaid
flowchart LR
  tick(["Every 60 s"])
  c1["Device allocated, temporary,<br/>expiry passed"]
  c2["Active test longer<br/>than max_duration"]
  c3["Else: no heartbeat for<br/>heartbeat_timeout"]
  r1["Device to resetting<br/>owner and expiry cleared"]
  r2["Test marked timeout<br/>device to resetting"]
  r3["Test marked hung<br/>device to resetting"]
  tick --> c1 --> r1
  tick --> c2 --> r2
  tick --> c3 --> r3
```

The checker runs every 60 seconds in the server process. It frees nothing directly: an expired or abandoned device goes to `resetting` and waits for an admin to return it to `free`. Devices in `testing` are skipped by the lease check; a running test is bounded by its own `max_duration` (default 240 minutes) and `heartbeat_timeout` (default 10 minutes) instead, both settable per test. An expired lease leaves its `AllocationHistory` row without an end time.

### Tests, heartbeats and lease extension

`POST /start_test` needs the device in `allocated` with an unexpired lease. If the request names a `user_email`, it must be the owner (403 otherwise). If `expected_duration` (1 to 1440 minutes) is longer than the time left on a temporary lease, the lease becomes now + `expected_duration` + 15 minutes. This is the only way to extend a lease today.

`POST /test_heartbeat` takes no token. It records the heartbeat so the test is not marked hung; it does not move the lease expiry. The guide text inside `allocator.xts` says heartbeats extend the allocation; the code does not.

`POST /end_test` records the result, adds the test time to the allocation's history and moves the device back to `allocated`.

**Planned:** `POST /renew_allocation` (owner only, bounded per renew and in total), heartbeats that extend the lease while a test runs, and an `xts allocator renew` command: [#39](https://github.com/rdkcentral/xts_allocator_server/issues/39).

## Person: allocate and release

```mermaid
sequenceDiagram
  autonumber
  actor P as Engineer
  participant X as xts allocator
  participant A as Allocator
  P->>X: alloc Cisco@TestRack1/Slot1 2h
  X->>A: POST /allocate_slot + Bearer<br/>{user.email, slot.target_id, duration}
  Note over A: pick free slot (rack/slot, else platform)<br/>free to allocated, owner, expiry = now + 2h<br/>open AllocationHistory row
  A-->>P: JSON: slot_id, target_id, owner_email, allocation_expiry
  Note over P,A: engineer uses the box
  P->>X: release_me 5
  X->>A: POST /deallocate_slot + Bearer {user.email, slot.id}
  Note over A: user.email must be the owner, else 403<br/>allocated to free, owner cleared<br/>close AllocationHistory row
  A-->>P: Slot deallocated successfully
```

## Auth and rate limits

```mermaid
sequenceDiagram
  autonumber
  participant C as Client (xts, curl)
  participant A as Allocator
  C->>A: POST /login {email, password}
  A-->>C: access_token (8 h), refresh_token (30 d)
  C->>A: POST /allocate_slot, Authorization: Bearer access_token
  alt no or bad token
    A-->>C: 401
  else role below route minimum
    A-->>C: 403 (audited)
  else over rate limit
    A-->>C: 429 + Retry-After
  else allowed
    A-->>C: 200 + JSON
  end
```

`POST /login` checks an email and password against a fixed list of three demo accounts in `auth.py`, one per role. It returns an HS256 JWT access token (8 hours) and a refresh token (30 days); `POST /refresh` swaps the refresh token for a new access token. The signing key comes from `JWT_SECRET_KEY`.

Roles are ordered `readonly` < `engineer` < `admin`; a route that needs a role accepts that role or higher.

| Needs | Routes |
|---|---|
| admin | `/change_device_state`, `/audit/logs`, `/audit/summary`, `/audit/events/types` |
| engineer | `/allocate_slot`, `/deallocate_slot`, `/borrow_slot`, `/return_borrowed_slot`, `/start_test`, `/end_test`, `/add_slot`, `/update_slot`, `/delete_slot` |
| no token | every GET (lists, search, `box_status`, history, exports, health, `/allocator.xts`), `POST /list_slots`, `POST /devices/search`, `/test_heartbeat`, `/allocate_permanent`, `/report_status`, federation `/register` and `/heartbeat` |

No route requires exactly `readonly`, so a readonly token reaches what an anonymous caller reaches.

Rate limits are a sliding 60-second window held in the server's memory, keyed on the request's `user.email` or else the client IP. They are checked after the token. A caller over the limit gets 429 with `Retry-After`.

| Limit per 60 s | Routes |
|---|---|
| 20 | `/add_slot`, `/delete_slot` |
| 30 | `/allocate_slot`, `/deallocate_slot`, `/borrow_slot`, `/return_borrowed_slot`, `/change_device_state`, `/start_test`, `/update_slot` |
| 60 | `/end_test`, `/list_slots`, `/devices/search` |
| 120 | `/test_heartbeat`, `/device/<id>/box_status` |

**Planned:** an agent role that may allocate, renew, run tests and release but not change devices, racks, state or federation, with its own rate limit and audit entries naming the agent and its owner: [#40](https://github.com/rdkcentral/xts_allocator_server/issues/40).

## Audit log

The `audit_logs` table records successful and failed logins, and every request refused for too low a role. Each entry holds the time, event type, user, role, source IP, endpoint and result. Admins read it through `GET /audit/logs` (filters and paging), `/audit/summary` and `/audit/events/types`. `audit_log.py` also defines entries for allocation, release, state change, device changes and tests, but no route writes them yet; allocations are traced through `AllocationHistory` and `TestExecution` instead.

## Federation

```mermaid
flowchart TB
  master["Master allocator<br/>a normal allocator with peers registered"]
  s1["Allocator lab 1<br/>own DB, racks, slots"]
  s2["Allocator lab 2<br/>own DB, racks, slots"]
  a1["xts alias allocator<br/>profile allocator.env"]
  a2["xts alias allocator-lab2<br/>profile allocator-lab2.env"]
  s1 -- "register,<br/>heartbeat" --> master
  s2 -- "register,<br/>heartbeat" --> master
  master -. "list_slots<br/>fan-out" .-> s1
  master -. "list_slots<br/>fan-out" .-> s2
  a1 -- "allocate, release" --> s1
  a2 -- "allocate, release" --> s2
```

Every allocator owns its own database, racks and devices. A master is an ordinary allocator that others have registered with: a peer calls `POST /register` (name, URL, location) and then `POST /heartbeat` on the master. Nothing in this repository sends those calls automatically; an operator or script does. The master marks a peer `offline` after 5 minutes without a heartbeat, and `unreachable` when a proxied call fails.

The master gives one read-only view of the fleet: `GET /servers` lists peers, `GET /servers/<id>/devices` proxies one peer's `/list_slots`, and `GET /devices/federated` fans out to every online peer and tags each device with its server. Allocation, tests and release always go to the allocator that owns the device.

## Reaching the allocator through xts

```mermaid
sequenceDiagram
  autonumber
  actor P as Engineer
  participant X as xts
  participant A as Allocator server
  P->>X: xts alias add http://server:5000/allocator.xts --name allocator
  X->>A: GET /allocator.xts
  A-->>X: commands, guides, formatters
  P->>X: xts allocator register
  Note over X: writes ~/.xts/config/allocators/allocator.env<br/>(server URL, email, name)
  P->>A: POST /login, then export XTS_ALLOCATOR_TOKEN
  P->>X: xts allocator list_free
  X->>A: GET /list_slots
  A-->>X: JSON
  X-->>P: formatted table
```

The server publishes its command file at `/allocator.xts`. Adding it as an alias gives the `xts allocator ...` commands:

```bash
xts alias add http://<server>:5000/allocator.xts --name allocator
xts allocator register      # once: server URL, email, name -> profile file
export XTS_ALLOCATOR_TOKEN=<access_token from POST /login>
xts allocator list_free
xts allocator alloc Cisco@TestRack1/Slot1 2h
xts allocator release_me 5
```

`register` writes a profile to `~/.xts/config/allocators/<alias>.env`, so each server added under its own alias name (for example `allocator-lab2`) keeps its own server URL and identity. Commands read the profile and `XTS_ALLOCATOR_TOKEN`.

The commands are grouped as **user commands** (`list*`, `search_*`, `describe_box`, `alloc*`, `release*`, `borrow_box`, `return_borrow_box`, guides, `register`, `whoami`) and **test automation** (`start_test`, `heartbeat_test`, `end_test`, `active_test`, `get_state`, `set_state`, `status` and others). Every command that calls an engineer or admin route sends `Authorization: Bearer $XTS_ALLOCATOR_TOKEN` and stops with a message naming `POST /login` when the token is unset ([#36](https://github.com/rdkcentral/xts_allocator_server/issues/36)).

`alloc*` and `release*` print the server's JSON as it comes. `list*`, `search_*` and `describe_box` pass it through formatters inside `allocator.xts` and print tables for people.

`bin/allocator` is a standard-library Python CLI that drives the same API without xts; `bin/allocator smoke` checks health, adds a slot, allocates it, runs a test lifecycle and releases it against a live server.

## Agents

```mermaid
sequenceDiagram
  autonumber
  participant G as Agent (runs xts allocator)
  participant A as Allocator
  G->>A: alloc vendor_x 2h
  A-->>G: slot_id, target_id, allocation_expiry
  G->>A: start_test slot_id name expected_duration
  A-->>G: test_execution_id (lease extended if the test is longer)
  loop within heartbeat_timeout (10 min)
    G->>A: heartbeat_test test_execution_id
    G--)A: renew slot_id (planned #35;39)
  end
  rect rgb(255, 243, 224)
    Note over G,A: finally: on success, failure or cancel
    G->>A: end_test test_execution_id status
    G->>A: release_me slot_id
  end
```

An agent can use the allocator today the way a script does: run `xts allocator` commands with an engineer token, start a test with an `expected_duration` that covers the work, heartbeat inside `heartbeat_timeout`, end the test, and release in a `finally` step so a failed or cancelled run still returns the device.

```mermaid
flowchart LR
  agent["AI agent"]
  mcp["xts MCP server<br/>xts_core #35;84"]
  skill["Allocator skill<br/>served by the server<br/>#35;41"]
  xts["allocator.xts<br/>inputs metadata #35;37<br/>JSON output #35;38<br/>renew command #35;39"]
  server["Allocator server<br/>agent role, own rate limit #35;40<br/>POST /renew_allocation #35;39<br/>vDevice slots #35;42"]
  agent -.-> mcp -.-> xts -.-> server
  agent -.-> skill
  classDef planned stroke-dasharray: 6 4,fill:#f6f6f6,color:#555
  class mcp,skill planned
  classDef partly stroke-dasharray: 6 4
  class xts,server partly
```

| Planned | Issue |
|---|---|
| Descriptions and typed `inputs` on each `allocator.xts` command, so tools are described to an agent | [#37](https://github.com/rdkcentral/xts_allocator_server/issues/37) |
| JSON output for every user command (`XTS_OUTPUT=json` or `--json`), so agents never parse tables | [#38](https://github.com/rdkcentral/xts_allocator_server/issues/38) |
| Lease renewal and heartbeats that extend the lease | [#39](https://github.com/rdkcentral/xts_allocator_server/issues/39) |
| Agent role tied to an owning person, with its own rate limit and audit entries | [#40](https://github.com/rdkcentral/xts_allocator_server/issues/40) |
| Agent skill in `skills/allocator/SKILL.md`, also served by the server, covering release-in-finally, renewal, fewest devices, JSON output, and asking a person before destructive steps | [#41](https://github.com/rdkcentral/xts_allocator_server/issues/41) |
| vDevice slots (`kind: vdevice`) booked the same way as real devices | [#42](https://github.com/rdkcentral/xts_allocator_server/issues/42) |
| xts commands exposed to agents as MCP tools; the allocator gets this through `allocator.xts` with no server of its own | [rdkcentral/xts_core#84](https://github.com/rdkcentral/xts_core/issues/84) |

## Glossary

| Term | Meaning |
|---|---|
| Slot | A device position in a rack; one device per slot. Slot id and device id are the same number. |
| target_id | `platform@rack/slot`, built from a device's platform, rack and slot names. |
| Lease | A temporary allocation's expiry time (`allocation_expiry`). |
| Master, peer | An allocator that others register with, and an allocator registered with it. |
