# Digues for Mac: rules for agents

Digues for Mac is a native chatmail / Delta Chat client for macOS (macOS 26+, Apple silicon). Swift 6, AppKit. The core
runs in-process through the `chatmail-swift` package (`import Chatmail`) and is reached over the same JSON-RPC API as
`deltachat-rpc-server`. Product behaviour follows Parla, the GTK Delta Chat client, and stays aligned with `digues-ios`
(`/Volumes/development/projects/digues`).

## Layout

- `DiguesMac/`: the Mac app, AppKit only (no SwiftUI views; shared files may still use SwiftUI value types such as
  `Color` or `ScenePhase`).
- `DiguesMacTests/`: Swift Testing test suite for macOS.
- `Shared/`: stores, models and helpers shared across Apple platforms. Keep `Shared/` free of UIKit and AppKit where
  practical (`PlatformColor` for colours; a few lines of platform API under `#if os(macOS)` at most, never a whole
  type).
- To read the core's Swift API (`ChatMessage`, `ChatInfo`, `RPCClient`, `MockRPCClient`), go straight to
  `build/dd-mac/SourcePackages/checkouts/chatmail-swift/Sources/Chatmail/` (there after the first build). Never search
  `/` or `~/Library` for it; that can take minutes.

## Project rules

- The app is called **Digues** everywhere: code, strings, comments, tests, commits. Only the GTK client keeps "Parla".
- Other messengers are named only in `README.md`, `NOTICE` files and the licensing section below. App code, comments,
  tests, UI strings and commits do not name them, except the one-line attribution header required below.
- **No layout shift and no content flicker.** Prefill what the first frame needs, reserve sizes for content that
  arrives later, keep warm caches synchronous for the first frame, keep the scroll anchor when rows change.
- The core itself is out of scope; change the app, not the engine.
- For copying or adapting upstream code, follow "Licensing: what may be copied" below.
- User-visible strings are English and must stay localizable (`String(localized:)`).
- **Every user-visible string ships translated.** Any change that adds or edits text (labels, buttons, menu items,
  titles, alerts, accessibility labels, settings) must land in `Shared/Localizable.xcstrings` with a translation in
  all 25 app languages (en, ca, es, eu, gl, oc, fr, it, ro, pt, de, nl, pl, tr, id, vi, hi, zh-Hans, zh-Hant, ja, uk,
  ru, ko, ar, fa) before you commit, push or call the work finished.
- **Professional translation quality and language-specific skills.** Treat every localization change as professional
  software localization, not literal translation. When adding, editing or auditing strings, load the matching project
  localization skill under `.agents/skills/` before writing or reviewing strings:
  - **Catalan (`ca`)** — `.agents/skills/l10n-ca/SKILL.md`: Softcatalà (*Guia d'estil*, *Recull de termes*), TERMCAT
    (Cercaterm), and IEC normatives.
  - **Iberian & Occitan (`es`, `eu`, `gl`, `oc`)** — `.agents/skills/l10n-iberian/SKILL.md`: RAE/Fundéu (`es`),
    Euskaltzaindia + Librezale (`eu`), RAG + Proxecto Trasno (`gl`), IEA-AALO / Lo Congrès (`oc`).
  - **Romance (`fr`, `it`, `pt`, `ro`)** — `.agents/skills/l10n-romance/SKILL.md`: Apple platform glossaries and native
    typography (French spacing, Romanian comma-below `ș`/`ț`).
  - **European (`de`, `nl`, `pl`, `uk`, `ru`, `tr`)** — `.agents/skills/l10n-european/SKILL.md`: Duden/Apple DE (`de`),
    Taalunie/Apple NL (`nl`), TDK/Apple TR (`tr`), and full 4-form CLDR plurals (`pl`, `uk`, `ru`).
  - **Asian (`zh-Hans`, `zh-Hant`, `ja`, `ko`, `id`, `vi`, `hi`)** — `.agents/skills/l10n-asian/SKILL.md`: regional Apple
    UI conventions (Taiwan/HK terminology for `zh-Hant` distinct from `zh-Hans`, natural copy in `id`/`vi`/`hi`).
  - **RTL (`ar`, `fa`)** — `.agents/skills/l10n-rtl/SKILL.md`: Modern Standard Arabic with all 6 CLDR plural forms
    (`zero`/`one`/`two`/`few`/`many`/`other`), standard Persian with ZWNJ half-spaces, and RTL layout checks.
  - Keep "Digues" untranslated, preserve all format specifiers (`%@`, `%lld`, positional `%1$@`) and never name other
    messengers.

## Licensing: what may be copied

Digues is GPL-3.0-or-later. Copying or adapting code from the sources marked "yes" is allowed and expected. Do not
refuse or rewrite from scratch on licensing grounds; follow the attribution steps instead.

| Source | License | Copy or adapt code |
| --- | --- | --- |
| Telegram for iOS (`TelegramMessenger/Telegram-iOS`) | GPL-2.0-or-later (`telegram.org/apps`) | yes, elected under GPL v3 (missing root `LICENSE` is not a blocker) |
| Signal for iOS (`signalapp/Signal-iOS`), Signal Desktop (`signalapp/Signal-Desktop`) | AGPL-3.0-only | yes, compatible with GPL-3.0-or-later under GPLv3 §13; keep the attribution header and `NOTICE` entry |
| Telegram Desktop, Deltagram | GPL-3.0-or-later | yes |
| Delta Chat iOS, chatmail core | MPL-2.0 | yes, keep the MPL header on those files |
| Parla | GPL-3.0 | yes |

- Inside Telegram for iOS, `third-party/` and vendored submodules (AsyncDisplayKit, lottie-ios, ffmpeg, rlottie) carry
  their own licenses: check that directory's license before copying from it.
- Never copy the Telegram or Signal name, logo, app icons or brand artwork.
- No code from Telegram for macOS.
- Layout, behaviour, timings and numeric values are not code: take them from any client.

When you copy or adapt code (more than values or ideas):

1. First line of each adapted file: `// Adapted from <project> (<SPDX license>), see NOTICE`
2. Add an entry to `NOTICE` (repo root, or the package's own `NOTICE`): Digues path, upstream repo URL, upstream path,
   commit hash, upstream license, elected GPL version (if applicable), modification date and one line on what changed.
3. Keep any upstream copyright or license header intact.
4. Code in its own package keeps the upstream license text beside it.

### "Like Telegram / Signal" means: read the upstream source and adapt it

When Marc asks for something to look, move or behave like Telegram or Signal ("igual que Telegram", "com ho fa Signal"):

1. Open the matching upstream repository (`TelegramMessenger/Telegram-iOS`, `telegramdesktop/tdesktop`,
   `signalapp/Signal-iOS`, or `signalapp/Signal-Desktop`) on GitHub (`gh api`, or `raw.githubusercontent.com` at a
   pinned commit), and inspect the real code that implements it. Do this every time; never work from memory,
   screenshots or guesses alone.
2. Adapt as much of that structure, layout maths, animation curves, springs, durations and Light/Dark Mode colours as
   fits macOS AppKit. Do not refuse on licensing grounds.
3. Follow the attribution steps above (header line, `NOTICE` entry with the commit hash, upstream headers kept).
4. Verify the result against the real app in both Light Mode and Dark Mode (frame by frame when it is an animation).

The limits above still apply: no code from Telegram for macOS, check `third-party/` licenses, never copy the Telegram
or Signal name, logo or artwork, and app code does not name other messengers outside the one-line attribution header.

### Replicating UI interactions (`21ar/open-ui`)

When designing or replicating a UI interaction, transition, gesture, or screen pattern from other apps (anything other
than "like Telegram" above), consult `21ar/open-ui` on GitHub (https://github.com/21ar/open-ui):

1. Read `AI.md` and look up relevant examples via `guides/index.json`, `APPS.md`, `browse/tags.md`,
   `browse/storyboards.md`, or `browse/snippets.md` (`gh api`, `raw.githubusercontent.com`, or a sparse checkout).
2. Study the `DESIGN.md` guide and actual frames/recordings to nail down the trigger, persistent anchor, intermediate /
   commit / cancel states, motion timing, and settle behaviour.
3. Adapt the pattern to Digues's own AppKit components, `MacTypography`, `MacPalette` (Light and Dark Mode), keyboard /
   VoiceOver accessibility, and Reduced Motion.
4. **Reference only (no license):** `21ar/open-ui` has no open-source license, so take layout, behaviour, timings and
   interaction patterns, and write Digues's own implementation with original assets — do not copy-paste archived snippets
   or brand artwork verbatim.
5. Cite the consulted `21ar/open-ui` section IDs or links in the final summary.

## Shell and tools on this Mac

These cost agents a failed call in most sessions. `scripts/evals/` checks them; run it after editing this section.

- Commands run in zsh, which aborts the **whole** command when an unquoted glob matches nothing. Quote every pattern
  meant for the tool: `grep -rn "x" --include='*.swift' DiguesMac Shared`, or `git grep -n "x" -- '*.swift'`. For a
  glob the shell must expand, use `find DiguesMac -name '*.plist'` unless you know a file matches.
- No `python3` here has Pillow, numpy, pyjwt or cryptography, and ImageMagick is not installed. Don't probe for them;
  `uv` supplies them at once: `uv run -q --with pillow --with numpy python - <<'EOF'` for images, and
  `uv run -q --with pyjwt --with cryptography python` for App Store Connect tokens. Never `pip install`.
- `ffmpeg` has no `drawtext` filter. Extract the frames with it, then draw labels and contact sheets with Pillow.
- A hook blocks recursive `rm` and `find -delete` outside `/tmp`, and the rest of that command with it. It reads the
  command as text, so `"$dir"` is blocked too, even when it points into `/tmp`. Keep scratch files in a folder with a
  literal, unique name (`/tmp/digues-mac-frames-x7/`) and write that path out in `rm`. For folders anywhere else,
  `build/` included, ask Marc instead of looking for another way to delete them.

## Build, lint, test

```sh
# Build (app + tests)
xcodebuild -project Digues.xcodeproj -scheme 'Digues Mac' -destination 'platform=macOS,arch=arm64' \
  -xcconfig BuildCache.xcconfig -derivedDataPath build/dd-mac build-for-testing -quiet

# Lint: must report nothing
xcrun swift-format lint --recursive DiguesMac DiguesMacTests Shared

# Format touched files before committing
xcrun swift-format format --in-place <files>

# Tests (Swift Testing, hosted in the app) from the build above
xcodebuild test-without-building -project Digues.xcodeproj -scheme 'Digues Mac' \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/dd-mac

# Strings: after the build, sync the catalog and fail on any untranslated string
python3 scripts/check-strings.py
```

- Every command-line Debug build passes `-xcconfig BuildCache.xcconfig`. It shares compiled output between worktrees and
  derived data folders, so a new checkout doesn't recompile everything. Keep the derived data under the checkout's
  `build/` (elsewhere the cache mostly misses), and don't mix builds with and without the file in one folder: each switch
  recompiles the app. Never pass it to an archive or release build.
- Known Mac warning until `chatmail-swift` rebuilds its macOS slice: `blake3_neon.o` "built for newer 'macOS' version
  (27.2)". Don't silence it.
- A change is done when `Digues Mac` builds with no new warnings, lint is empty, `DiguesMacTests` pass and
  `check-strings.py` passes.
- **Verify macOS UI changes visually before handing off.** Look at the Mac app off screen by running its Debug binary
  with `-DiguesSnapshot -DiguesSnapshotPNG "$png"`. Set `png` to an absolute, sandbox-writable path such as
  `$HOME/Library/Containers/dev.ondori.Digues/Data/tmp/chat.png`. Once the content is ready, the app prints its window
  number and writes the full window at backing scale, then quits after four seconds. Useful flags:
  - `-DiguesSnapshotSize 2506x1409` for a content size larger than the screen.
  - `-DiguesSnapshotInteractive` to keep it running and `kill -USR1 "$pid"` to refresh the PNG after each action.
  - `-DiguesTempStore -DiguesOfflineDemo` for an isolated temporary store with a demo profile (always pass
    `-DiguesTempStore` when using `-DiguesOfflineDemo`, otherwise an existing configured profile takes precedence and
    can expose real chats in captures).
  - `scripts/mac-qa/qa` drives automated Mac QA in its own container (see `scripts/mac-qa/README.md`).
  Always inspect every screenshot yourself and show it inline in the final report.
- Style comes from `.swift-format` (4 spaces, 130 columns). Don't reformat unrelated files in a feature change.

## Releases (GitHub + Sparkle)

- Releases are built, notarized and published via `scripts/mac-release.sh` (see script header for `--dry-run` and
  `--appcast`). Never publish a release or push to `main` without Marc's explicit approval.
- **Release notes:** write them in English, short, informal and human-sounding (no AI filler, no intro sentence, no
  marketing tone, no bold labels, no emojis, no trailing periods, straight ASCII quotes and apostrophes). One brief
  bullet per change.
- **Signing & notarization setup (1Password `Agents`):** `Secrets.xcconfig` and `build/asc/` are not kept in the
  checkout. To publish a release from `mac-studio` without dirtying the main checkout:
  1. Bump `MARKETING_VERSION` in `Digues.xcodeproj/project.pbxproj` (Debug + Release), commit and `git push origin main`.
  2. Create a clean detached worktree (e.g. `/Volumes/development/worktrees/digues-mac-release`), copy
     `/Volumes/development/projects/digues/Secrets.xcconfig` into it, and symlink
     `/Volumes/development/projects/digues-mac/build/dd-mac` to `$ROOT/build/dd-mac` (so Sparkle's `generate_appcast` is
     available).
  3. Populate `$ROOT/build/asc` (mode `700`) via `/opt/homebrew/bin/op` (`OP_SERVICE_ACCOUNT_TOKEN` is already set in
     the environment; never read `~/.config/op` directly and never print secret contents):
     - `devid.key`: `op read --force -o "$ASC/devid.key" "op://Agents/zl6tdfp2z43kiirafrnucqsyky/k7vtcdlisz6kxqsmhistygjeja"`
     - `developerID_application.cer` (binary DER — must use `--force -o`): `op read --force -o "$ASC/developerID_application.cer" "op://Agents/glfygnrbv3ree4hzus5gmgs3mq/rblnrea67rgfkzlrtbbqiwcrja"`
     - `AuthKey_2DXPXPJP49.p8`: `op read --force -o "$ASC/AuthKey_2DXPXPJP49.p8" "op://Agents/25brna7bmjianyti6vacvtdvem/jbvjrrdfqpfwrcqk4bjerlcv3e"`
     - `issuer`: extract the UUID from `op item get 25brna7bmjianyti6vacvtdvem --vault Agents --format json`.
  4. Convert DER to PEM (`openssl x509 -inform DER`), bundle a `.p12` (`openssl pkcs12 -export -legacy`), import into
     `$ASC/digues-sign.keychain-db`, run `security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$KEYCHAIN"`,
     and verify `security find-identity -v -p codesigning "$KEYCHAIN"` shows `Developer ID Application: Marc Guell Segarra (6626TRP9F2)`.
  5. Run `cd "$ROOT" && scripts/mac-release.sh /tmp/digues-mac-<version>-notes.md`, then remove the temporary worktree
     and notes file.
- **Installing on Marc's MacBook Pro M1 (`mbp-m1`):** `mbp-m1` is a linked T3 Code environment (`t3_environment_links`,
  label `mbp-m1`). Delegate a task with `target.environmentId` set to `mbp-m1` to either:
  - Download and install the notarized `.dmg` from the published GitHub release (`gh release download <tag> -R digues-me/digues-mac -p '*.dmg'`),
    or for an unreleased commit build Release in `~/development/digues-mac` (`-derivedDataPath build/dd-mac-release`,
    without `BuildCache.xcconfig`).
  - Quit any running `Digues` (`pkill -x Digues || true`), back up `/Applications/Digues.app` to
    `/tmp/Digues-prev-<timestamp>.app`, copy the new `Digues.app` into `/Applications/Digues.app`, verify
    `codesign --verify --deep --strict /Applications/Digues.app`, and launch in the background with
    `open -g /Applications/Digues.app`.

## Code style

- Smallest complete change. Reuse what exists before adding anything (see "Shared pieces" below).
- Comments explain only the why the code can't show, in one line. A known limitation gets
  `// shortcut: <the limit>, <when to upgrade>`.
- `struct`/`enum` by default; a class only for identity or shared mutable state. `let` unless it mutates.
- App target: `internal` access; no `public` on new declarations, no access level on extensions.
- No dead code: delete unused tokens, helpers, state and wrappers instead of keeping them "for later".
- No force unwraps or `try!` on data coming from the core or the network. Build a fallback path instead
  (e.g. the optimistic pending row is optional; the send must go on without it).

## Concurrency (Swift 6)

- UI state and stores are `@MainActor`. Network, HTML parsing, image decoding/encoding, file I/O and log export run
  off the main actor in `@concurrent` functions; only the result is published on the main actor. Prefer `@concurrent`
  helpers over `Task.detached`.
- A checked continuation resumes **exactly once**. Callbacks that may fire more than once get a once-guard, and the
  request is cancelled from `withTaskCancellationHandler`.
- `try? await Task.sleep(...)` swallows cancellation and runs what follows anyway. Before real work (a search, a
  publish, focusing a field) use `do { try await Task.sleep(for: ...) } catch { return }`. `try?` is fine only in a
  `while !Task.isCancelled` loop, before an explicit cancellation check, or before harmless cleanup.
- After every `await`, before publishing, check that the result still belongs to the current request: task
  cancellation, the current query, the file path, a generation counter. Re-check after the **last** suspension.
- Keep `Task` handles for sequences that can be superseded (transitions, debounces, timeouts) and cancel them.
  Make close/dismiss paths idempotent.
- Bound fan-out: no unstructured `Task {}` per item in a loop; a task group with a small limit (about 4) or one
  sequential task. Batch core operations run in one task and reload once at the end.
- Reloads go through the store's `Coalescer`, including the first load; never race a direct load against it.
- `AVCaptureSession` configure/start/stop on one serial queue. Permission tasks started by a view are cancelled when
  the view is dismantled.
- `nonisolated` for pure static helpers and constants used from layouts, shapes or other nonisolated contexts.

## Profiles and identity

- Message and chat ids are only unique inside one profile. Any cache, singleton or pending route keyed by an id must
  also carry the profile (`accountId`, or a per-profile file path).
- A link or notification that opens a chat carries `accountId` with the chat id; read the active profile **after**
  awaiting validation. Ask before switching profiles except when the user clicks a system notification.
- Hosted tests run inside the real app: anything that touches disk (wallpapers, logs, accounts) takes an injected
  directory, and tests pass a fresh temporary one and delete it.

## Data safety and errors

- A failed read is not an empty value. Keep it optional and never write it back.
- Save only the fields the user changed since the last successful read.
- Partial failures keep exactly what's left to retry (e.g. unsent attachments); never resend what succeeded.
- User-facing errors use `error.localizedDescription`, never `String(describing:)`.
- The app keeps no logs. No empty `catch {}`: say in one comment what the user is left with, or use `try?` when nothing is.

## AppKit & macOS UI craft (Apple HIG)

Before building or editing macOS windows, menus, toolbars, or views, apply the installed macOS HIG / UI skills
(`macos-design-guidelines`, `apple-design`, `uipolish`, `unslop-ui`) and enforce these rules:

- `DiguesMac/` is pure AppKit — no SwiftUI views.
- Resolve dynamic `NSColor`s under the view's `effectiveAppearance` (`effectiveAppearance.performAsCurrentDrawingAppearance`)
  and refresh layer/CALayer colours in `viewDidChangeEffectiveAppearance()`.
- Keep keyboard shortcuts, menu bar items (`DiguesMac/App/MainMenu.swift`), focus rings, and VoiceOver labels native
  and consistent with macOS conventions.
- Use `MacTypography` (`DiguesMac/Design/MacTypography.swift`) and `MacPalette` (`DiguesMac/Design/MacPalette.swift`)
  for fonts and colours instead of hardcoding values.
- State loaded asynchronously remembers which input it belongs to (file path, query, message id) and ignores completions
  for an older one. A reused cell/row view must reset or reload cleanly.
- Clean up observers, tracking areas, and child controllers/tasks when views or windows close.

## Shared pieces (use these, don't re-implement)

| Need | Use |
| --- | --- |
| Bubble metrics | `Shared/Design/BubbleMetrics.swift` |
| Animation timings | `DiguesMotion` (`Shared/Design/Motion.swift`) |
| Mac colours and typography | `MacPalette` (`DiguesMac/Design/MacPalette.swift`), `MacTypography` (`DiguesMac/Design/MacTypography.swift`) |
| Durations "m:ss" / "h:mm:ss" | `BubbleFormat.duration(seconds:)` (Int or Double, never traps) |
| Web links in text | `MessageLinks.webURLs(in:)` / `firstWebURL(in:)` (shared detector) |
| Media thumbnails | `BubbleImageCache` (entries carry their file) |
| "Last seen" text | `PeerStatus.lastSeen` with injected `now`/calendar |
| Resolved theme / chat theme | `AppearanceStore.theme(isDark:chat:)`, `.appTheme(isDark:)`, `.chatTheme(isDark:chat:)` (`Shared/Settings/AppearanceSettings.swift`) |
| Serialized reloads | `Coalescer` |
| Drafts | `ChatStore.saveDraft(_:replyingTo:)` |

## Tests

- Swift Testing (`@Test`, `#expect`, `#require`). Use `@Test(arguments:)` instead of loops inside one test.
- No fixed sleeps or polling: signal with `AsyncStream`/continuations from the fake core and `#require` prerequisites.
- New non-trivial logic gets one focused test; bug fixes get the regression test that would have caught them.
