2026-12-14: Arjun confirmed in T3 Code that Firstmate supervises its own crew and remains a full peer of the other operators.
This keeps one owner for a request while allowing another operator to give a second opinion.
The crew reporting, secondmate channel, review and approval rules stay in force.
Firstmate still handles fleet-wide notices, the open-items sweep, Jade intake and checkout sync.
Main and branch heartbeats still review the full fleet view and act on unclaimed Waiting Unheld rows.
Recording a peer's decision leaves that peer responsible for acting on it.
This change leaves existing worker limits and host placement rules in place.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| Limit supervision to Firstmate's crew and keep ownership with the operator that accepted the request | `AGENTS.md` | Section 1 supervisor scope | carried | 35a1b8e6 |
