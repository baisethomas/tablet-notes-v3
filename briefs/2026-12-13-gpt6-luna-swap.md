# Brief: Swap gpt-4o-mini to gpt-6-luna before the Jan 14, 2027 shutdown (TAB-149)

**Project:** Tablet Notes (runs: cloud)
**Created:** 2026-12-13
**Status:** open
**Linear:** [TAB-149](https://linear.app/loomlogiclabs/issue/TAB-149/swap-gpt-4o-mini-to-gpt-6-luna-before-jan-14-2027-shutdown) (related: TAB-138, TAB-120)

## Task

OpenAI retires `gpt-4o-mini` from its API on Jan 14, 2027 (https://developers.openai.com/api/docs/deprecations) and recommends `gpt-6-luna` as the replacement. In Tablet Notes, `gpt-4o-mini` powers summarize, chat, and suggested questions (`tablet-notes-api/netlify/functions/summarize.js`, `tablet-notes-api/netlify/functions/chat.js`). Move those to `gpt-6-luna`, but only after one confirming eval run shows the earlier result holds under the harness's final rules.

Baise's decision (2026-12-13): "Do the confirming run first, then open the gpt-6-luna swap PR." He approved **one** confirming run. It costs OpenRouter credits and sends real sermon transcripts to outside models, so keep it to the minimum: `gpt-6-luna` at the 5,000-token output cap versus the `gpt-4o-mini` baseline. No other candidates, and no second run without Baise's OK.

What the TAB-138 harness (merged as PR #92, merge commit `9de9c4f`) found so far:

| | `gpt-6-luna`, 5,000-token cap | `gpt-4o-mini` today |
|---|---|---|
| Quality /100 | 79.0 | 63.7 |
| All required sections | 96% | 63% |
| p95 latency | ~35 s | 12.6 s |
| Cost per summary | 0.80x | 1x |

- No candidate works by swapping only the model string at the current 2,000-token cap.
- Both earlier reports predate the harness's final evidence rules and the TAB-120 prompt change, so they can't be re-reported. That's why the confirming run is needed (PR #92 body, Handoff).

Linear (workspace loomlogiclabs, team TAB):
- Claim TAB-149 before starting: assign or comment, and move it to In Progress.
- The work branch and PR include the TAB-149 issue ID.
- New bugs and follow-ups become linked Linear issues before the session ends.
- When the swap PR opens, move TAB-149 to In Review. Master Chief moves it to Verified after the Verifier reports VERIFIED. Only Baise sets Done.

### Phase 1: confirming run

Use the harness at `tablet-notes-api/scripts/model-eval/` on current `main` (read its `README.md` for the standards). Final rules mean: two judges from different vendors (the defaults `anthropic/claude-sonnet-5.5` and `openai/gpt-6.2-sol`; a single vendor can only give PROVISIONAL), judgments hashed to the summary they graded, a recorded `plan.json`, and the input snapshot in `runs/<run>/inputs/`. The verdict must come out PASS or FAIL, not INCOMPLETE or PROVISIONAL.

```
cd tablet-notes-api/scripts/model-eval
node eval.js pull   --source supabase --users <Baise's own user uuid> --n 12
node eval.js run    --run confirm-gpt6-luna --models "openai/gpt-4o-mini;openai/gpt-6-luna [5000 tok]"
node eval.js judge  --run confirm-gpt6-luna
node eval.js report --run confirm-gpt6-luna
```

- Always pass `--models` with exactly those two labels. Without it, `run` tests every candidate in `config.json`, which spends more credits and sends more transcripts out.
- Use only Baise's own sermons (`--users`), as the earlier runs did. Don't use `--source assemblyai --all-users`.
- Use at least 12 transcripts, the size of the two-judge run behind the 79.0 score.
- If `run` or `judge` is interrupted or leaves jobs with no result, re-running the same command resumes it. That is part of the same run, not a second run.
- Never commit `data/` or `runs/`, transcripts, model outputs, or keys. Report aggregate numbers only.
- Post the confirming run's results as evidence: the verdict, quality score, all-required-sections rate, completion rate, p95 latency, cost ratio, and both chat-contract results for each model, plus the run's `plan.json` settings (transcript count, repeats, judges).

### Gate

Stop and report, and do **not** open the swap PR, if any of these is true:
- The report is INCOMPLETE or PROVISIONAL and can't be completed by resuming the same run.
- Quality is worse than `gpt-4o-mini`: `gpt-6-luna` fails a judged gate relative to the baseline, or its quality score is not above the baseline's.
- p95 latency risks the 55 s abort: `gpt-6-luna` fails the harness's latency gate (p95 over 45 s), or any generation hits the 55 s deadline.
- Any other gate in the harness fails for `gpt-6-luna`.

Report the numbers and the reason, and leave TAB-149 for Baise to decide.

### Phase 2: swap PR (only if the confirming run holds up)

- Change the model from `gpt-4o-mini` to `gpt-6-luna` for summarize, chat, and suggested questions. Today those are `summarize.js` (the completion call, plus the model named in its log lines) and `chat.js` (the suggested-questions call and the chat call).
- Raise the output cap to 5,000 where the confirming run shows it's needed. `summarize.js` sets `max_tokens` by length today (1,000 short, 2,000 default, 3,000 long). Keep the chat calls' caps (500 and 1,000) unless there's evidence they need a change, and say so.
- Address the timeout risk. `gpt-6-luna`'s p95 was about 35 s against 12.6 s today. `summarize.js` aborts at 55 s, and the TAB-120 heading retry shares that same 55 s budget. Netlify's synchronous limit is 60 s and can't be configured, and `netlify.toml` notes 26 s on some plans for the streaming path. Options include streaming, a background function with a longer budget, or a retry/fallback. The Builder picks the approach and explains why in Shape & why, including how the heading retry fits in the budget.
- Don't change the harness baseline in `config.json`, and don't touch `support-automation`, which also names `gpt-4o-mini` but is out of scope.
- The PR follows the Ratchet format below.

## Complete means

- [ ] TAB-149 is claimed, and the confirming run's results are posted as evidence (verdict, quality, sections rate, completion rate, p95 latency, cost ratio, chat contracts, plan settings), with the gate outcome stated.
- [ ] The confirming run used only `gpt-4o-mini` and `gpt-6-luna [5000 tok]`, two judges from different vendors, and came out PASS or FAIL, not INCOMPLETE or PROVISIONAL. Its `plan.json` shows this.
- [ ] If the gate failed: no swap PR was opened, and the report says which gate condition failed.
- [ ] If the gate passed: a swap PR is open with TAB-149 in its branch and title, and TAB-149 is In Review.
- [ ] `summarize`, `chat`, and suggested questions call `gpt-6-luna`. `rg gpt-4o-mini tablet-notes-api/netlify/functions` finds no model or log reference left (a comment that explains history is fine if it's called out in the PR).
- [ ] The summary output cap is 5,000 where needed, and the PR says which caps changed and why.
- [ ] Latency evidence: the PR shows the chosen timeout approach keeps summaries inside the platform limit, backed by the confirming run's latency numbers (p95, max, and count over 55 s) and a test or measurement of the new path. The TAB-120 heading retry is accounted for.
- [ ] All API tests green (`npm test` in `tablet-notes-api`), with the count reported.
- [ ] The PR head SHA has a green `ios-simulator` GitHub Actions run, and a green Ternary review check.
- [ ] Ratchet compliance: `.ratchet/STATE.md` is in the diff; the PR body has What changed / Shape & why / Verification / Residue / Handoff; Verification is split into RAN / READ / ASSUMED / INCONCLUSIVE with ASSUMED not empty; `.ratchet/DECISIONS.md` is append-only. If any bug is fixed along the way, RRR applies.
- [ ] No transcripts, model outputs, `data/` or `runs/` contents, or keys are committed. The PR body includes a deploy note (the API auto-deploys through Netlify on merge).

## Evidence required

- The confirming run's `report.md` numbers (aggregate only) and verdict, plus `plan.json` and `judges.json` contents showing the models, transcript count, and two judge vendors.
- The gate decision: pass, or the condition that failed.
- Swap PR URL and head SHA, and confirmation that TAB-149 is In Review.
- `rg` output showing no `gpt-4o-mini` left in the summarize and chat paths.
- The diff of model and cap changes, and the timeout approach with its reasoning.
- Latency evidence for the new path.
- `npm test` output, and URLs of the green `ios-simulator` and Ternary checks on the head SHA.
- Confirmation that no user content or secrets were committed.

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
- any eval run beyond the one confirming run Baise approved
- pay (OpenRouter credits beyond that one run)
- force-push

## Original intake

> Do the confirming run first, then open the gpt-6-luna swap PR.

## Notes from the CoS

`gpt-4o-mini` shuts down Jan 14, 2027, and TAB-149 targets Jan 7. The earlier scores predate the harness's final rules and the TAB-120 prompt, so the confirming run decides whether the swap goes ahead. Open brief PRs #89 and #108 are still open in tablet-notes-v3, so this brief's PR is held under the one-open-brief rule until Baise decides.
