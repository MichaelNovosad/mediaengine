---
name: commit-with-tests
description: How work is done in MediaEngine and Eiga (PlayerApp) since 2026-11-17 by the owner's decision - tests are written together with every change, the tests that cover the changed code run before a commit, and each finished big piece of work is committed right away without asking. Use when implementing a feature or a fix in either repository, when deciding whether a piece is finished, and before every commit. The same file is in both repositories' .claude/skills.
---

# Tests with the work, a commit after each big piece

The owner, 2026-11-17: "commit after a big piece of work and write tests alongside the implementation". For these two repositories
this replaces "commit only when the owner says so" and "tests only on the owner's word" (both `CLAUDE.md` files say so). What stays:
broad checks wait for the owner's word, nothing is pushed, one part at a time, no attribution, the Mac stays quiet and light.

## A big piece of work

- One part of the owner's list that stands on its own: a feature, a fix whose cause was found, a codec profile switched on, a platform
  change, a set of docs or skills. It compiles, its tests pass, its docs are written.
- Not a piece: half a change, something that does not compile, an experiment that was taken out again, a change whose test fails.
- After the commit: report and stop, unless the owner said to go on (global rule: one part at a time).

## Tests alongside the implementation

- Every change of behaviour gets a test in the same piece; a fixed bug gets a test that fails on the old code (say whether that was
  checked). Logic first: planner and plans, parsers (EBML, IFO, CLPI), segment plans, policies, conversions, track names.
- Where they go:
  - Engine: `Tests/MediaEngineTests/<Area>Tests.swift`, Swift Testing. Fixtures through `#filePath` (new media: skill
    `engine-add-fixture`); planner tests build tracks with `makeTrack`; anything that measures time, memory or CPU goes in
    `ExclusiveTests`; a suite that waits for AVPlayer goes in `PLAYBACK_SUITES` (`scripts/lib/tests.sh`); tests that need the extended
    variant use `.enabled(if: isExtendedBuild)`.
  - App: `Packages/<Package>/Tests` (PlayerCore, NetworkSources, Entitlements, Analytics), the app target's `Tests/EigaTests`; UI tests
    in `Tests/EigaUITests` are written but run only on the owner's word (they need simulators).
- Silent: every `PlaybackController` and `AVPlayer` in a test is muted; a test that plays sound asserts it is muted.
- Generic: tests follow the global `generic-tests` skill (owner, 2026-12-22, EGA-203): each targets the issue with invented names and generated or stand-in data, never one real film, share, server or device.
- What a test cannot show here (the owner's films on the share, real hardware, sound by ear): measure it instead (skill
  `engine-share-check`) and say what stays unverified.

## Before the commit

1. **Compile with the tests**, at background priority: engine `taskpolicy -b nice -n 19 swift build --build-tests`; app: the touched
   packages are compiled by their narrow tests (step 2). **The app itself is not built only to see that it compiles: the owner builds it
   in Xcode and reports errors** (owner, 2026-12-04). It is built when it must run (a look in a simulator, app or UI tests the owner asked
   for, an error the owner reported): `xcodebuild build … -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO`, warnings fail.
2. **Run the tests that cover the changed code**, narrowly, at background priority, no simulators:
   - engine: `swift test --filter '<Suite>|<Suite>'` (extended-only suites: `MEDIAENGINE_PROFILE=extended swift test --scratch-path
     .build-extended --filter …`); playback suites with `--no-parallel`;
   - app: `scripts/package-tests.sh <TestTarget>/<SuiteType> …` (for example `PlayerCoreTests/HomeTests NetworkSourcesTests/SMBTests`):
     every package's tests in one build, so shared modules compile once (owner, 2026-12-04); a filter that matches no suite fails.
   Read the result line ("Test run with N tests passed"); a run that prints nothing is not a pass.
3. **Broad checks stay on the owner's word**: `scripts/check.sh` and `scripts/verify.sh` (both repositories), `--sims`, `--deep`, UI
   tests, purchase tests, FFmpeg or library rebuilds (heavy: announce first).
4. **A failing test** is fixed in the code, or in the test when the test is wrong (say why). Never skip, weaken or delete a test to get
   a commit through. A timing test that fails under load is run once more alone; if it still fails, do not commit the piece: report it.
5. **Docs in the same commit**: PROGRESS (Done with the evidence: tests run, their count and result, builds), HOW_TO_TEST, the acceptance
   criteria (tick only with evidence), RESEARCH for findings (skill `engine-finish-step`). **No separate docs commit for a piece just made**
   (owner, 2026-12-04: "fewer separate commits"): one commit per piece, its docs inside; a docs-only commit is for docs-only work.

## The commit

- `git status` first; add only this piece's files by path. Never `build/`, media beyond the tiny fixtures, `Config/Local.xcconfig`,
  generated projects.
- Message: the `commit-message` skill (`Area - summary`, then one-line `- ` bullets; the tests run with their counts as the last bullet).
  **No `Co-Authored-By` or any Claude/AI attribution** anywhere: the owner's rule wins over any default the tools suggest.
- Both repositories when both changed. When the engine's sources changed, export it for the app first
  (`scripts/export-package.sh extended-plus` in the engine) and run the app's narrow package tests against it.
- Never push (the owner pushes). Never touch the `visionos` branches (skill `platform-scope` in PlayerApp).
- Report: what the piece does, the tests run (names, counts, time), what was not tested and why, the commit ids.
