# stow: optional pass horizon

The `stow` skill reads this reference during a full pass in a home whose `config/stow-pass-horizon` presence flag exists.

Opt in where admission and decay are not commensurable.
A pass admits the findings that pass produced, so growth is a per-pass quantity, while a wall-clock horizon alone is a per-day one.
In a home that stows daily those two rates diverge by the stow cadence, an entry the fleet keeps exercising never sits unreinforced for 30 wall-clock days, and the date horizon is evaluated vacuously every pass while the file only grows.
A home stowed monthly already exceeds its date horizon on a single pass and gains nothing from the flag.

While the flag is present:

- An `aging` entry is stale at whichever horizon it reaches first: 10 passes that evaluated it without reinforcing it, or 30 days since its last-reinforced date.
- A `perishable` entry is stale at whichever it reaches first: 3 unreinforced passes, or 7 days.
- Reinforcement refreshes the date and clears the counter, and nothing else clears it, so the evidence hard rule in step 4 stays the only way an entry renews its lease.
- An existing dated marker with no `/N` reads as counter zero, so a home that opts in migrates nothing.
- Removing the flag returns the home to the default contract on its next pass: any `/N` already written is then neither read nor advanced, and is left in place rather than rewritten.
