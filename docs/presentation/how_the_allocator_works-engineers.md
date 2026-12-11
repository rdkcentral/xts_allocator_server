---
# Copyright 2026 RDK Management
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# SPDX-License-Identifier: Apache-2.0
marp: true
theme: default
paginate: true
size: 16:9
style: |
  section { font-size: 26px; }
  section.diagram h1 { font-size: 36px; margin-bottom: 8px; }
  section.diagram p { text-align: center; margin: 0; }
  table { font-size: 22px; }
---

# How the XTS allocator works: engineers

Architecture, key flows, commands, and what is planned

<!-- Twenty minutes. Everything shown is in the code on the PR #31 branch, landing on develop; dashed boxes and "planned" labels link their issues. -->

---

# What is it?

- The XTS allocator books test devices: which box is free, who has it, until when
- One HTTP service and one database; people reach it through `xts allocator`
- Leases expire and hung tests are caught, so boxes don't sit idle
- AI agents are next: planned in #37 to #42

<!--
One line to remember: the allocator is the booking system for test devices. It doesn't run tests; it decides who may use which box.
-->

---

# The big picture of testing

![w:1150](../diagrams/big-picture.svg)

- Highlighted: the allocator, which books the device every test runs on
- Dashed: planned, with its ticket

<!--
Every test needs a device, and the highlighted box is how one gets booked and given back. The rest of this talk opens it up.
-->

---

<!-- _class: diagram -->

# Context

![h:540](../diagrams/context.svg)

<!-- One Sanic process on port 5000, one SQLite or PostgreSQL database. The expiry checker is an asyncio task in the same process, every 60 s. The server publishes /allocator.xts for xts. -->

---

<!-- _class: diagram -->

# Data model

![w:1180](../diagrams/data-model.svg)

- Device id is the slot id; slot name unique within its rack; racks created by `add_slot`
- Also stored: network addresses, `control_uris`, `external_equipment`

<!-- AuditLog and the federation Server table stand alone with no foreign keys. AllocationHistory has one row per booking; TestExecution one per test. -->

---

# target_id: `platform@rack/slot`

| Form | Server picks |
|---|---|
| `Cisco@TestRack1/Slot1` | That slot if free and platform matches, else any free `Cisco` |
| `TestRack1/Slot1` | That slot if free |
| `Cisco` | First free device of that platform |
| `5` (xts) or `slot.id` (API) | That device if free, else 409 |

- Built on every response, never stored; platform `unknown` when unset

<!-- Note the fallback: a platform@rack/slot that is taken still books another box of the same platform. Callers that need a specific box should check the returned target_id. -->

---

<!-- _class: diagram -->

# Device states

![w:1150](../diagrams/device-states.svg)

- Entering `free` or `resetting` clears owner and expiry
- Admin `change_device_state` also moves most states to `maintenance` or `offline`

<!-- Seven states in state_machine.py. One function enforces the transition table; illegal moves are 400. Nothing automatic returns resetting to free; an admin does. A testing device cannot be released: end the test first. -->

---

# Leases

- **Temporary:** `/allocate_slot`, 1 min to 1 week; no duration means no expiry
- **Permanent:** `/allocate_permanent` by id, no expiry; takes no token today
- **Borrow:** `/borrow_slot`, default 4 h, original owner restored on return
- Release needs request `user.email` = owner (403 otherwise)
- Owner is the body's `user.email`, not the token's identity

<!-- Durations: 30m, 2h, 1.5h, or plain minutes. Each booking opens an AllocationHistory row; release closes it. -->

---

<!-- _class: diagram -->

# Expiry checker, every 60 s

![w:1180](../diagrams/expiry-checker.svg)

- Skips devices in `testing`; tests bounded by `max_duration` 240 min, `heartbeat_timeout` 10 min
- Expired lease leaves its history row open

<!-- Everything lands in resetting, never free. Both test limits can be set per test in start_test. -->

---

# Tests, heartbeat, extension

- `start_test`: device `allocated`, lease unexpired, optional owner check
- If `expected_duration` > time left: expiry = now + expected + 15 min
- `test_heartbeat`: no token; keeps test alive; **does not** move expiry
- `end_test`: result recorded, back to `allocated`
- **Planned** [#39](https://github.com/rdkcentral/xts_allocator_server/issues/39): `POST /renew_allocation`, heartbeat extends lease, `renew` command

<!-- start_test is the only way to extend a lease today. The guide text in allocator.xts claims heartbeats extend the allocation; #39 fixes that one way or the other. -->

---

<!-- _class: diagram -->

# A person allocates and releases

![h:540](../diagrams/seq-person.svg)

<!-- The xts command builds the JSON body from the profile written by register, and sends the bearer token. -->

---

<!-- _class: diagram -->

# Auth

![h:560](../diagrams/auth.svg)

<!-- Login checks a fixed list of three demo accounts in auth.py, one per role. HS256 JWT, key from JWT_SECRET_KEY; access 8 h, refresh 30 days. Logins and refused-role requests are written to the audit log. Auth is checked before the rate limit. -->

---

# Roles, rate limits, audit

| Needs | Routes |
|---|---|
| admin | `change_device_state`, `/audit/*` |
| engineer | allocate, deallocate, borrow, return, start/end test, add/update/delete slot |
| no token | all GETs, `test_heartbeat`, `allocate_permanent`, `report_status`, federation |

- Sliding 60 s window in memory, per `user.email` or IP: 20 to 120 per route; 429 + `Retry-After`
- Audit log: logins and refused requests; admin reads `/audit/logs`
- **Planned** agent role [#40](https://github.com/rdkcentral/xts_allocator_server/issues/40)

<!-- No route requires exactly readonly, so a readonly token reaches what anonymous does. audit_log.py defines allocation, state and test entries, but no route writes them yet. The agent role is a capability set, not a number in the hierarchy. -->

---

<!-- _class: diagram -->

# Federation

![h:420](../diagrams/federation.svg)

- Peers `POST /register` and `/heartbeat` on the master; offline after 5 min silence
- Master: `/servers`, `/servers/<id>/devices`, `/devices/federated` (read-only)

<!-- Nothing in this repo sends register or heartbeat automatically; an operator or script does. Booking always goes to the owning allocator. Each server is its own xts alias with its own profile. -->

---

<!-- _class: diagram -->

# Reaching it through xts

![h:540](../diagrams/xts-reach.svg)

<!-- register writes ~/.xts/config/allocators/<alias>.env. Since #36, every command that calls an engineer or admin route sends the bearer token and stops with a clear message when XTS_ALLOCATOR_TOKEN is unset. alloc and release print raw JSON; list, search and describe_box print tables. -->

---

<!-- _class: diagram -->

# An agent's run today

![h:560](../diagrams/seq-agent.svg)

<!-- An agent can do this now with an engineer token. Renew is planned (#39). The finally block is the rule: end any open test, then release, whatever happened. -->

---

<!-- _class: diagram -->

# Planned for agents

![w:1200](../diagrams/agents-planned.svg)

- Issues: [#37](https://github.com/rdkcentral/xts_allocator_server/issues/37) to [#42](https://github.com/rdkcentral/xts_allocator_server/issues/42), and [xts_core #84](https://github.com/rdkcentral/xts_core/issues/84)

<!-- MCP comes from xts_core #84: xts exposes alias commands as tools, so the allocator needs no MCP server. Order: inputs, JSON, renew, agent role, skill. All are stacked on PR #31. -->

---

# Where to read more

- [How the allocator works](https://github.com/rdkcentral/xts_allocator_server/blob/develop/docs/how_the_allocator_works.md)
- [Architecture](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/architecture.md), [endpoints](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/endpoints.md), [RAFT integration](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/raft_integration.md)
- [PR #31 Land Phase 1-3](https://github.com/rdkcentral/xts_allocator_server/pull/31)
- [xts_core #84: xts over MCP](https://github.com/rdkcentral/xts_core/issues/84)
