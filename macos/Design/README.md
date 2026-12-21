# Three small ideas for faster Rex tab switching

Design study, 18 December 2026 · Rex for Mac 1.0.1 and CLI 1.0.1, API revision 31. The native picker now supports **See the match**. Recent tabs and status in the footer remain proposals. The [interactive demo](tab-switching.html) uses five sample tabs and never calls Rex.

## 1. Jump back with an empty Tabs search

**Try it.** Start in Editor. Press Return to jump to API tests, then Return again to get back. The demo reopens automatically. In Interdimux, use **⌘3** to enter Tabs.

Start with a short, in-memory history per Mac client. In Tabs with an empty query, select the last confirmed tab other than the current one. Keep the default All tree and its previous-session behavior intact. Once the user types, text relevance wins. Use recency only for equal matches. Freeze the selection after a keystroke or arrow press so a late host cannot steal Return.

Record the origin and successful switches. Use the existing physical host, session and tab identity. Skip removed, stale and re-registered targets. Never record previews or speculative requests. This works without an additional call on open. Rex exposes [window changes](https://www.superlogical.com/rex/docs/reference/events#session-events) for a later experiment, but an event alone does not establish which client made a switch.

A [Mac community request for recent tabs](https://discord.com/channels/1546797889009881158/1572489210873651283) is deferred. This approach reuses the picker and Return. For a permanent jump to a known remote tab, see [M-837](https://linear.app/embe221ed/issue/M-837/jump-to-pinned-remote-tabs-from-a-key-without-opening-the-picker).

## 2. See the match

**Try it.** Type `pblsh` to compare Publish packages and Publish docs. The matched letters pick up the theme accent and a heavier weight. Switch to Paths to see where a path matched. Clear the query to remove the emphasis.

The helper asks Nucleo for positions only after ranking and limiting the results. It maps complete graphemes, including emoji and composed accents, back to the displayed fields. An invisible command or parent session can explain a result without marking unrelated title letters.

[M-938](https://linear.app/embe221ed/issue/M-938/show-the-letters-matched-by-rex-fuzzy-search) tracks the visual checks and the comparison against the same 5,000-row corpus. To measure repaint cost, run `python3 macos/benchmark_render.py --mode note --matches --runs 3`. This alternates two queries on a stable result list and checks the rendered title pixels.

## 3. Let the selected tab tell you what it needs

**Try it.** Type `tst` and use ↓ to move from “Approval needed · Update snapshots?” to “Running · 68%”. Only the footer changes. Keep the host visible, especially when local and remote tabs have similar names.

Use a verified [Rex program status](https://www.superlogical.com/rex/docs/build/program-status#states) already collected for the selected pane. Show a short reason when blocked or a reported percentage when working. Respect hidden titles and fall back to the existing location when data is missing, stale or ambiguous. Skip polling, animation, extra badges and terminal capture. Start locally. [M-834](https://linear.app/embe221ed/issue/M-834/show-agents-on-remote-hosts-in-attention-and-next-agent) covers remote status, [M-570](https://linear.app/embe221ed/issue/M-570/honor-title-suppression-when-native-rows-show-rex-program-status) covers privacy, and [M-517](https://linear.app/embe221ed/issue/M-517/use-rex-events-to-keep-the-native-macos-picker-live) covers keeping rows current.

## Where Rex already helps

- The [experimental quick switcher](https://www.superlogical.com/rex/docs/reference/mac-settings#setting-experimental-features-new-quick-switcher) already combines sessions, blocks and reporting processes. Mac 1.0.1 also adds [list-specific bindings](https://www.superlogical.com/rex/changelog). Keep keyboard conventions consistent, with plain letters always available for typing in search.
- [Session links](https://www.superlogical.com/rex/changelog) could fit in Actions as **Copy Session Link** once Rex exposes a verified way to obtain one. Track that work in [M-932](https://linear.app/embe221ed/issue/M-932/offer-copy-session-link-for-rex-targets-with-a-verified-link-format). Avoid guessing a link format from a host label.
- Rex has a configurable Undo Close window. Its [server API](https://www.superlogical.com/rex/docs/reference/api#clientundoclose) requires an undoable close and keeps history per client. Verify ownership and recovery across reconnects before offering Undo in the picker. Keep confirmation for Close.

**First experiment.** Try recent tabs and match highlighting independently. Compare a repeat jump, a fuzzy lookup and two identically named tabs on different hosts. Count keystrokes, time to the correct tab and wrong destinations. A faster wrong jump is a failure.
