2026-12-23: the Lavish adapter reaches a board on this machine over loopback instead of the address in its saved link, once `/health` there proves the same session store.
Nova's handoff `nova-lavish-boards-time-out-on-the-tailnet-ad-cf` reported that Heimdall's `http://<MagicDNS name>:4387` accepts a connection and never answers; the main firstmate specified the change.
Why: a saved link is an address for a browser, and the machine that serves it may not reach itself there.
On lavish-axi 0.1.98 and 0.1.103 a new poll over such a link does not hang, because the client also tries loopback, but it replaces the shared server when that server never registered the link's address, which cuts off every other board's poll.
An https link, which `LAVISH_AXI_PUBLIC_URL` makes Lavish save, was refused outright, and handing its port to lavish-axi would start a second server on the same store.
The loopback port behind an https link comes from the `tailscale serve` config `bin/fm-lavish-link.sh` already reads, so no port is guessed.

| What | Files or functions | Upstream code touched | Status | Last checked sync |
| --- | --- | --- | --- | --- |
| A saved Lavish link whose host is this machine is polled, replied to, adopted and ended over loopback after a bounded `state_id` proof, an https link is accepted on those terms or refused, and any other http link keeps its address | `bin/fm-procevent-lavish.sh` (`saved_session`, `host_is_this_machine`, `loopback_serves_store`, `apply_session_host`, `cmd_end`, header ROUTING), `bin/fm-lavish-link.sh` (`--loopback-port`), `tests/fm-procevent-lavish-route.test.sh`, `tests/fm-procevent-lavish-route-live-e2e.test.sh` | `bin/fm-procevent-lavish.sh` (`saved_session`, `apply_session_host`, `cmd_arm`, `cmd_adopt`), `docs/configuration.md`, `docs/verification/process-event-sources.md` | carried | ed7ea46a |
| A website capture prints its `session-url:` in the phone-openable form | `bin/fm-lavish-url.sh` (`cmd_snapshot`), `tests/fm-lavish-url.test.sh` | `bin/fm-lavish-url.sh` (`cmd_snapshot`) | carried | ed7ea46a |
