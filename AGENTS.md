# AGENTS.md

**CPM DIVE** is a native Swift 6 macOS desktop AI assistant with MiniCPM-o 5.5 real-time voice/vision control, multi-model desktop planning, and strict local safety gates.

## Commands

Use Swift 6.4+ (full Xcode).

```sh
scripts/check-portable.sh                    # check portable module import & trap rules
scripts/test.sh                              # build with -warnings-as-errors and run non-privileged tests
scripts/test.sh --filter CPMDiveCoreTests    # run a single test target or suite
scripts/package-app.sh --install             # build release, sign, and install to ~/Applications/CPM DIVE.app
open "$HOME/Applications/CPM DIVE.app"       # launch packaged app
```

- Prefer `scripts/test.sh` over bare `swift test` so TCC/Aqua-only tests are skipped cleanly.
- Never launch the bare SwiftPM executable directly; macOS would attribute permissions to the terminal instead of `com.cpmdive.app`.

## Package Map

- `Sources/CPMDiveCore`: shared models, `FastPath` grammar, safety gate, events, journal (portable).
- `Sources/CPMDivePlatform`: protocols for screen, input, apps, audio, overlay, and secrets (portable).
- `Sources/CPMDiveProviders`: decision, text, and speech model providers (portable).
- `Sources/CPMDiveRuntime`: agent loop, planner, routing, execution, MiniCPM-o 5.5 realtime session, configuration, onboarding (portable).
- `Sources/CPMDiveMac`: macOS Accessibility, screen capture, input, audio, speech, visual overlays, windows, updates (macOS only).
- `Sources/CPMDiveApp`: app entry point, menu bar icon, and menu controller (macOS only).
- `Sources/cpmdive-mcp`: MCP executable placeholder (portable).

## Hard Rules

- Zero third-party dependencies.
- Keep Swift 6 strict concurrency clean with zero warnings; maintain macOS 14 compatibility (`#available` for newer APIs).
- Portable targets must not import Apple-only frameworks (`AppKit`, `CoreGraphics`, `AVFoundation`, `Security`, `os`, etc.) and must not use `precondition`/`fatalError` without `// portable-allow-trap: <reason>`.
- Every user-facing string should support Simplified Chinese (`chinese:`) via `appText` / `localizedText`.
- An idle app must not run polling loops, timers, or capture.
- Never log, persist, or include real API keys, user utterances, or screen contents in logs, errors, or tests.
- The safety gate (`Sources/CPMDiveCore/Safety`) has final authority. Never loosen blocks on password fields, password managers, payment cards, identity/bank data, or prompt injection in page content.
- Do not modify macOS TCC permissions, read/overwrite user keychain secrets, or click system permission dialogs.
- Run `scripts/check-portable.sh` and relevant tests before handing off changes.
