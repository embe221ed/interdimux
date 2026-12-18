# Rex picker review · 18 December 2026

[Linear M-936](https://linear.app/embe221ed/issue/M-936/redesign-the-rex-picker-and-speed-up-opening-refreshing-and-switching) covers the picker redesign, opening and remote refresh. The same pass covered [Return during opening](https://linear.app/embe221ed/issue/M-832/apply-typed-text-and-enter-during-the-native-pickers-opening-refresh) and [tiled zoom on cancellation](https://linear.app/embe221ed/issue/M-933/preserve-tiled-zoom-when-the-rex-terminal-picker-closes-on-newer).

## Design

The wide panel separates scopes and hosts from results. The compact panel moves the same filters below search. This follows Apple’s guidance on [sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars) and [lists](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables). The session tree keeps meaningful indentation. Hover and VoiceOver expose the numbered shortcuts. A remote group names its host, and the footer follows the selected destination even when the results are capped.

[Raycast’s list controls](https://developers.raycast.com/api-reference/user-interface/list) informed the search accessories and separate preview. [Warp’s session navigation](https://docs.warp.dev/terminal/sessions/session-navigation/) and [VS Code Quick Open](https://code.visualstudio.com/docs/editing/getting-started/tips-and-tricks) informed the keyboard workflow. Ctrl+Tab steps through matching live tabs while search keeps focus. Return commits the selection. See the [picker guide](../../macos/README.md) for all shortcuts.

## Measurements

The figures are median milliseconds on one Mac with Rex 1.0.1, API revision 31. These stages overlap during use. Adding them together would overstate the time to open. Background load varied during the run.

| Operation | Comparison | Updated | Samples per path |
| --- | ---: | ---: | ---: |
| SSH inventory and tab layouts through an existing Rex forward | 546.44 | 290.40 | 12 |
| Private socket inventory and layouts, 12 tabs | 98.57 | 48.81 | 12 |
| Private server jump between two tabs | 51.57 | 3.77 | 20 |
| Private server jump across 32 tabs | 55.12 | 8.44 | 20 |
| Cached reopen, 620 synthetic remote rows | 26.24 | 19.33 | 12 |
| Cached reopen, 4,832 synthetic remote rows | 87.73 | 32.95 | 12 |
| Remote-only search, 4,832 synthetic remote rows | 10.24 | 6.23 | 189 |
| Mixed search, 50 rows | 0.71 | 0.73 | 240 |
| Mixed search, 500 rows | 1.72 | 1.55 | 240 |
| Mixed search, 5,000 rows | 6.50 | 4.39 | 240 |
| Mixed search, 10,000 rows | 11.55 | 7.13 | 240 |

- The first two rows compare a session-only bootstrap followed by the layout reader with one bootstrap for the same known sessions. Both paths include CLI startup and JSON decoding. The read-only SSH run alternated the order and checked physical host identity, inventory and ordered tab IDs for every pair. It used an existing connection. Cold SSH setup, per-pane metadata and GUI presentation are outside these times.
- Local jumps compare the current checked one-shot path with a ready spare. Each jump really changed focus in a disposable Rex session. The fixture simulated the app list and acknowledgment, verified the active window and excluded spare startup. No live Mac app switch was timed.
- Synthetic runs compare optimized helpers from `b34af1b` and this change. The remote fixture used a local Rex shim with 20 sessions × 10 tabs or 32 sessions × 50 tabs and two panes per tab. Reopens measured the first cached reply before waiting for background discovery. Mixed queries used four processes per size and five measured 12-query cycles per process. Changes at 50 rows are within the observed variation. A separate set of 891 response comparisons checked selection, matching and ordering.
- At 1080 × 760, three offscreen runs of 108 measured updates each put the median layout time at 1.32 ms, down from 1.34 ms. Laying out 100 rows from empty took 3.38 ms, down from 3.72 ms. Full CPU bitmap painting took 20.16 ms, compared with 21.15 and 23.16 ms in two baseline batches. These measurements exclude the compositor and GPU. A regression test compares reused and newly laid out Unicode text after resizing and changing the palette.

## Regression checks

The private-server recovery test renames a live tab, simulates a failed connection, restores it, changes only the physical host ID with all session and tab IDs held constant, then restores the original host. It checks stale marking, eviction on identity change, recovery and the disappearance of a redundant layout call on warm refresh. Only the disposable fixture is changed.

Eight private Rex cancellation scenarios exercised tiled zoom, switching or clearing zoom, closing the origin, switching tabs, nested floats and a separately zoomed float. The legacy fallback is covered in Lua. The native tests also exercise fast Return, IME composition, a late older result, unknown switch outcomes, stale rows and keyboard navigation.

Run from the repository root on macOS. Set `BEFORE` to an optimized pre-change helper to compare searches.

```sh
bash macos/build.sh --no-restart
python3 dev/perf/rex-picker.py --baseline "$BEFORE" --candidate rust/target/release/imux
python3 dev/perf/rex-snapshot.py --jump --sizes 2 32 --samples 20
python3 dev/perf/rex-snapshot.py --helper rust/target/release/imux --sizes 1 12 100 --samples 12
python3 macos/benchmark_render.py --mode note --runs 3
python3 macos/render_fixture.py --output macos/build/rex-picker-2026-12-18
bash macos/test.sh
bash tests/test_rex_lua.sh
cargo test --release --locked --features macos-picker --manifest-path rust/Cargo.toml \
  --target "$(cargo --version --verbose | sed -n 's/^host: //p')" --no-fail-fast
cargo test --locked --features macos-picker --manifest-path rust/Cargo.toml --test mac_poke
cargo test --locked --features macos-picker --manifest-path rust/Cargo.toml --test mac_picker local_policy
```

The two `rex-snapshot.py` commands use disposable Unix sockets. They require no configured host or GUI. The existing [remote benchmark guide](../../macos/README.md) describes separate opt-in tests that exercise the Mac app and SSH.
