# Codex 이어가기 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [x]`) syntax for tracking.

**Goal:** 복원한 프로젝트에서 버튼으로 최근 Codex 대화 또는 세션 선택 목록을 연다.

**Architecture:** 기존 작업 폴더와 Codex의 `resume` 명령을 사용한다. 안전하게 인용한 번들 실행 스크립트를 정상 로그인 셸의 빈 프롬프트에서 실행하며, 사용자가 입력하거나 실행 중인 surface는 보존한다. Codex 기록과 인증은 Codex가 관리한다.

**Tech Stack:** Swift 6, AppKit, libghostty, macOS 14+, Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-11-codex-resume-design.md` (사용자 승인: 진행해).

## Global Constraints

- 프로젝트 폴더별 최근 세션을 사용한다. 자동 재개는 이번 범위가 아니다.
- 현재 `feat/codex-resume` 브랜치에서 구현하며 앱 UI는 한국어를 사용한다.
- 기존 입력·실행 작업·웹 칸을 닫지 않는다. 기존 빈 칸을 우선 사용하고 최대16칸을 지킨다.
- Codex 실행과 오류 출력 뒤에는 같은 칸의 셸로 돌아온다.
- 대화·인증 정보를 복사하지 않고 macOS 시스템 설정을 변경하지 않는다.

## Review Focus

- 공백·작은따옴표·명령 치환처럼 보이는 폴더명이 코드로 실행되지 않는다 (Task 1).
- Finder에서 실행한 앱에서도 셸 시작 파일의 Codex 경로를 사용한다 (Task 1).
- Codex 미설치·삭제된 폴더에서도 다른 프로젝트의 대화를 열지 않는다 (Task 1).
- 미전송 입력·IME·모바일 입력·실행 중인 작업을 재개 동작이 없애지 않는다 (Task 2).
- 비동기 종료 콜백·16칸 제한·탭 모드·복원·폴더 전환이 대상 칸을 바꾸지 않는다 (Task 2).

---

### Task 1: 재개 명령과 실제 셸 경계

**Files:** Create `Sources/ChopCore/CodexResume.swift`, `Tests/ChopCoreTests/CodexResumeTests.swift`.

**Interfaces:** Produces `CodexResume.Mode` (`latest`, `choose`) and `CodexResume.command(directory: String, mode: Mode, launcher: String) throws -> String`. Reject missing/unreadable directories and missing launcher resources before launch. A bundled POSIX launcher inherits PATH from the existing normal login shell; quoted paths and `--cd` pin the requested folder. The same parent shell continues after Codex exits or is missing.

- [x] Write failing execution tests using a real temporary executable named `codex`, isolated `ZDOTDIR`, and the real bundled launcher. Assert actual argv/cwd, literal special-character paths, latest versus picker, fallback execution and retained failure output. Reject invalid paths.
- [x] Run `swift test --no-parallel --filter codexResume` and observe missing-feature failure.
- [x] Implement the interface with fixed command templates and literal argument quoting.
- [x] Run the same filter; expect all new core tests to pass.
- [x] Commit command builder and its tests with a short Korean feature message.

### Task 2: 현재 작업을 보존하는 버튼·메뉴 연결

**Files:** Modify `TerminalView.swift`, `TerminalPaneView.swift`, `WorkspaceView.swift`, `AppDelegate.swift`; create `Tests/ChopTests/CodexResumeTests.swift`.

**Interfaces:** Task 1 command consumed by `WorkspaceView.resumeCodex(_:from:) async throws`, defaulting to the focused pane. `TerminalView.runCodexAtUntouchedPrompt(_:) async throws` waits for the normal shell and aborts on incoming input. `TerminalView.hasUserInput` conservatively tracks input and IME. `TerminalPaneView.canResumeCodexInPlace` allows empty or untouched idle terminals; `openCodex(command:) async throws` reuses that same normal shell, preserving its integration. Header and terminal menu invoke the same workspace operation.

- [x] Write failing native tests with real Ghostty surfaces and a temporary Codex executable: fresh shell reuse, typed/IME/mobile-input preservation, running-task preservation, empty-pane folder override, full-workspace failure, web protection and restored/tabbed operation.
- [x] Run `swift test --no-parallel --filter codexResume`; observe the missing native behavior.
- [x] Add the bundled launcher and conservative input tracking; use the existing shell and keep cancellation, pending-request coalescing and cleanup correct.
- [x] Add request routing, header history icon/context menu, and the two terminal menu entries. Validate and surface Korean errors before changing panes.
- [x] Run the same filter and affected terminal/layout tests; expect passing native behavior.
- [x] Commit integrated behavior, tests and the plan/spec status update together.

### Task 3: 실제 앱 검증과 전달

**Files:** Update `README.md` usage; no generated build files committed.

- [x] Run `./scripts/check.sh`; inspect individual test outcomes and final summary, including known baseline failures.
- [x] In a disposable app/session, exercise two project folders, latest/picker, app restart, shell return, narrow/light/dark/grid/tab UI. Use isolated executable fixtures where reopening a real user conversation would interfere with active work; identify that limit.
- [x] Perform a self-review and a fresh whole-branch review; fix material findings and run appropriate regression checks.
- [ ] Open a Korean-titled PR, inspect CI and reviews, merge only after successful CI, then update main.

## Review corrections

The initial zsh bootstrap was replaced after three failing regressions: preserve real bundled integration after Codex exits, inherit a non-zsh startup PATH, and retain unresolved restoration folders across another save/restart. The final flow types a fixed launcher command only at an untouched idle prompt; it preserves the same shell and uses Ghostty’s existing login-shell resolution. `PaneSnapshot.unresolvedDirectory` retains a missing project path until cwd changes.

## Verification before PR

- Release build, strict format, shell syntax, bundle signature and icon checks passed. The final full local run confirmed 98/110 tests before an existing WebKit test ended the host without a final summary.
- All 14 Codex tests passed together before execution recovery, including the three review regressions. After recovery, a selected run passed the five command tests and five layout tests, but native terminal creation failed in both new and existing window/zoom tests (13 issues). These are recorded failures, not a successful rerun. Full macOS CI must pass before merge.
- In the isolated packaged app, clicking the header icon launched the fixture with the requested project A directory and latest-session arguments; the four-pane layout remained intact. After recovery, the computer-use service could not find the test app window, so the remaining manual restart, second-project and appearance checks were not completed. Fixture execution does not verify a real saved user conversation or a Mac reboot.
- Fresh agent review found three important issues, all reproduced and fixed. Final changes were also self-reviewed; this is not external human approval.

## PR review corrections

The initial CI run completed all 110 tests successfully. CodeRabbit then found two additional issues: shells without prompt marks could never become ready, and a repurposed empty pane retained its unrelated missing-folder marker. The latter was regraded as important because it prevents later resume from a valid project. Both were reproduced before correction.

An idle check is shared by in-place selection and launch. Prompt marks remain the primary signal; the fallback checks a foreground shell with no child jobs or running threads and a terminal with canonical input and echo disabled. macOS login wrappers are limited to their single immediate shell child. Unknown states stay closed. It never reads terminal input or modifies the user's shell files. All 17 Codex tests passed together after these changes.

## Final packaged app verification

A fresh isolated bundle restored computer-use access. Header latest and terminal-menu picker actions both launched the requested project A fixture; project B launched with its own folder. The four-pane light layout (375-point panes) and dark tab layout were inspected. After quitting and restarting the app, the project B folder and focused window restored, no extra launch occurred automatically (three recorded launches remained three), and clicking resume produced the fourth launch in B. Codex fixture exit returned to the same parent shell. No real user conversation or Mac reboot was exercised.

The final local check again passed build, lint, signing and all tests preceding the existing WebKit host exit. All 17 feature tests passed both independently and within that run. The final CI must include all 113 tests and its final summary.
