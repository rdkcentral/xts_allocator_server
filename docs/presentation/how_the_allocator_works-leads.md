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


# How the XTS allocator works

One place to book test devices, for people today and AI agents next

<!-- Ten minutes: what the allocator is for, how people use it, and what is planned so agents can use it safely. -->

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

# The problem

- Test devices sit in racks across labs
- Teams need to know which box is free, who has it, and until when
- Abandoned bookings keep boxes idle
- Automation and AI agents now need boxes too, without a person in the loop

<!-- Without a shared booking system, boxes are held by word of mouth and spreadsheets. Boxes go idle when someone forgets them, and automation cannot book at all. -->

---

<!-- _class: diagram -->

# Inside the allocator

![h:520](../diagrams/context.svg)

<!-- One HTTP service with one database. People use it through xts; scripts through the same REST API or bin/allocator; RAFT pulls configs from it. Labs can register with each other. The agent box is dashed: planned. -->

---

# What people do

- Add the server once: `xts alias add http://<server>:5000/allocator.xts --name allocator`
- Find a box: `xts allocator list_free`, `search_by_platform`
- Book it: `xts allocator alloc Cisco@TestRack1/Slot1 2h`
- Give it back: `xts allocator release_me 5`
- Desk boxes can be held permanently, and borrowed when the owner is away

<!-- The server publishes its own command file, so updating the server updates the commands. A booking has a duration; when it runs out the box is taken back. -->

---

<!-- _class: diagram -->

# A box's life

![h:400](../diagrams/device-states.svg)

- Bookings expire; abandoned tests are caught by heartbeat
- Expired or hung boxes go to `resetting`; an admin returns them to `free`

<!-- Seven states. People and tests move boxes between free, allocated and testing. A background check every minute catches expired bookings and hung tests. -->

---

# Safe by default

- Sign in once, get an 8-hour token
- Roles: `readonly`, `engineer` (book, test), `admin` (change state, read audit)
- Rate limits per person stop runaway scripts
- Logins and refused requests are audited; every booking and test is kept in history

<!-- Engineers can book and release; only admins can force a state change or read the audit log. Some routes still take no token (heartbeat, permanent booking, status report, federation); the engineers' deck lists them. -->

---

<!-- _class: diagram -->

# Many labs, one view

![h:400](../diagrams/federation.svg)

- Each lab runs its own allocator; one master lists every box
- Each lab is a separate `xts` alias

<!-- Booking always happens on the lab's own server. The master only gives a combined read-only list. -->

---

<!-- _class: diagram -->

# Planned: agents as first-class users

![w:1200](../diagrams/agents-planned.svg)

<!-- None of this is built yet. Agents reach the allocator through xts exposed over MCP (xts_core #84), so the allocator needs no MCP server of its own. The agent role makes agent bookings visible and separately limited; the skill tells agents to release in a finally step and renew rather than over-book. -->

---

# Where to read more

- [How the allocator works](https://github.com/rdkcentral/xts_allocator_server/blob/develop/docs/how_the_allocator_works.md)
- [Architecture](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/architecture.md)
- [RAFT integration](https://github.com/rdkcentral/xts_allocator_server/blob/develop/design/raft_integration.md)
- [PR #31 Land Phase 1-3](https://github.com/rdkcentral/xts_allocator_server/pull/31)
- [Open issues](https://github.com/rdkcentral/xts_allocator_server/issues)
