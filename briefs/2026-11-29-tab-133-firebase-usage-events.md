# Brief: Log usage events with Firebase Analytics (TAB-133)

**Project:** Tablet Notes
**Created:** 2026-11-29
**Status:** open

## Task

Implement [TAB-133](https://linear.app/loomlogiclabs/issue/TAB-133/log-usage-events-so-weekday-use-has-a-baseline-events-only-never-content) as the last 1.0.2 foundations item still to build (parent [TAB-128](https://linear.app/loomlogiclabs/issue/TAB-128/redesign-release-102-foundations-analytics-scripture-and-timing-fixes); plan: [Tablet Notes redesign plan](https://linear.app/loomlogiclabs/document/tablet-notes-redesign-plan-968ebcacecea), "Measurement" in section 3). There is no record of when or how people use the app, so the redesign has no baseline. On current `main` @ `9088b62`, `Services/Analytics/AnalyticsService.swift` is empty, `AnalyticsServiceProtocol` has no implementation and no call sites, and Firebase Analytics is already linked (`FirebaseAnalytics` in the Xcode project) and `FirebaseApp.configure()` already runs in `TabletNotesApp.init`. Settings already has a "Usage Analytics" toggle bound to `settings.analyticsEnabled` (default `true`). Use that switch. Do not add a second one.

Baise approved **Firebase** as the provider on 2026-11-29. Implement behind the existing protocol, with a mock for tests, built once at the app root and injected (D-20260914-0000). Log these events, each once per action:

- app opened (foreground)
- sermon opened
- audio playback started
- search used
- note written (during recording, or edited afterwards)
- recording started, recording completed
- notification opened

Parameters are limited to non-content facts: service type, whether the sermon is the newest one, day of week, entitlement tier. **Never** note text, transcript text, summary text, sermon titles, speaker names, search queries, or email. Do not add events beyond this list. Do not send a user id, email, or other identity as a user property.

The app-opened event is logged from the app root, not from `MainAppView`'s initialiser (its init re-runs on every parent re-render). Turning the existing Settings switch off stops all events.

Out of scope, from TAB-133 and TAB-128: dashboards, targets, any event for screens that don't exist yet (daily page, responses), server-side analytics, any visual or navigation change, any change to the recording screen, any data-model change. Do not bump `MARKETING_VERSION` (TAB-136). Do not start TAB-136. Do not update App Store Connect privacy details or the privacy policy (operator-reserved). Do not add or commit a `GoogleService-Info.plist` or any other secret.

Linear (workspace loomlogiclabs, team TAB) is the source of truth.
- Claim TAB-133 before starting: assign or comment, and move it to In Progress.
- The branch and PR include the TAB-133 issue ID.
- New bugs and follow-ups become linked Linear issues before the session ends.
- When the PR opens, move TAB-133 to In Review. Only Baise sets Done.

Do not add new test skips (`-skip-testing` or equivalent) without flagging them in the PR body and in `.ratchet/STATE.md` for Baise to decide. Existing named skips in `.github/workflows/ios.yml` stay unless you actually fix those tests. Do not modify the `ios-simulator` workflow. The Builder should run on Grok and the Verifier on Composer, unless Baise says otherwise.

## Complete means

- [ ] TAB-133 is claimed, a PR is open with the issue ID in the branch and title, and TAB-133 is In Review.
- [ ] `AnalyticsService` implements `AnalyticsServiceProtocol` using the already-linked Firebase Analytics, is built once at the app root, and is injected. A mock exists for tests.
- [ ] Each listed event is logged from its real action site, once per action. No other events are added.
- [ ] A unit test asserts the parameter keys for every event against an allowlist of the non-content facts above, and fails when a disallowed key is added. A reviewer can confirm from the code that no parameter or user property carries user content, user id, or email.
- [ ] Turning the existing Settings "Usage Analytics" switch (`analyticsEnabled`) off stops all events. A test covers that.
- [ ] App-opened is logged from the app root on foreground, not from `MainAppView`'s initialiser.
- [ ] The PR states how the logged events can answer: of the people who recorded in a given week, how many opened the app on at least three other days. No dashboard is built.
- [ ] iOS build green. No new `AnyView`, `@StateObject` on `@Observable`, or `assumeIsolated`.
- [ ] Regression tests cover the event list, the allowlist, and the opt-out. `RRR: PROVEN` is in the PR body. Red-before-green is shown. Any throwaway red branch or draft PR is linked and is not merged.
- [ ] If a device build with the Firebase Analytics debug view was not run, write `skip: <reason>` and show the unit tests that stand in for "each event appears once per action". Do not hand that run to Baise as the only path.
- [ ] The PR head SHA has a green `ios-simulator` GitHub Actions run. No new test skips were added, or any new skip is flagged in the PR body and in `.ratchet/STATE.md`.
- [ ] The PR head SHA has a green Ternary review check.
- [ ] Ratchet compliance: five-section PR body with a non-empty ASSUMED, `.ratchet/STATE.md` updated (`[open PR #N]`, Last handoff), and the Firebase provider approval appended only to `.ratchet/DECISIONS.md` (Baise approved Firebase on 2026-11-29; do not claim the brief approved anything else).
- [ ] The PR body includes a deploy note (client-only expected; no API, env, or migration change) and names the App Store Connect privacy-details update as still reserved for Baise before TAB-136 submits.

## Evidence required

- PR URL and head SHA, plus confirmation TAB-133 is In Review.
- URL of the green `ios-simulator` GitHub Actions run on that head SHA (job name, conclusion, test count, and head SHA).
- URL or screenshot of the green Ternary review check on that same head SHA.
- `RRR: PROVEN` line and the red-before-green proof (red run or local/CI test output, and confirmation any throwaway red branch was not merged).
- Test output for the event list (once per action), the parameter allowlist (including a failing case when a disallowed key is added), and the opt-out switch.
- The list of event names and parameter keys actually logged, so they can be checked against TAB-133.
- Confirmation from the diff that no note, transcript, summary, title, speaker, search query, email, or user id is sent.
- `skip: <reason>` if the device analytics debug view was not run, plus the tests that stand in for it.
- The DECISIONS.md entry for the Firebase approval, the deploy note, and confirmation that no new unflagged test skips, version bump, API change, or committed secret landed.

## Ratchet repos

If the repo has `.ratchet/`, follow its AGENTS.md:
- Update `.ratchet/STATE.md`: tag the PR `[open PR #N]` and update Last handoff.
- Append medium-impact decisions to `.ratchet/DECISIONS.md` (append only; supersede, never edit).
- Write the PR body in five sections: What changed / Shape & why / Verification (split RAN / READ / ASSUMED / INCONCLUSIVE; ASSUMED never empty) / Residue / Handoff.
- Bug fixes include the `RRR: PROVEN` line from rrr.sh.
- Any skipped step is written as `skip: <reason>`.
- The Verifier will fail PRs missing these.

## Reserved for the operator

- merge
- deploy
- send / publish
- pay
- force-push
- App Store Connect privacy details
- privacy policy changes
- App Store submission / TAB-136
- adding or committing `GoogleService-Info.plist` or any other secret

## Original intake

> Yep. Keep moving this forward

> Use Firebase for TAB-133, and open the brief next to #89

## Notes from the CoS

TAB-40 (#107 @ `9088b62`) is merged and the API is live, so this is the last 1.0.2 build item before ship. Baise approved opening this brief PR alongside #89 (stuck-sermon-fixes) this once. `.ratchet/STATE.md` on `main` still describes TAB-40 as open; update it on this PR. Treat the file on `main` as the starting point, not as live status.
