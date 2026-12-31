# ProsperFlow working loop

Every thread follows this loop. "I" and "me" mean the founder.

**Context:** I'm a beginner founder in Kano. Staff run the shop phones, internet is unreliable, phones are cheap and small, and money must be exact. I test on a Samsung tablet. You can't run a real device, so real-device testing is done by me, step by step.

For every feature or fix:

1. **UNDERSTAND:** read the relevant code and live data structure first. Ask me only what you truly can't find out yourself.
2. **PLAN:** a short plan covering the data model, files, migration of old data, risks and the PR breakdown. Wait for my OK.
3. **SQL:** give me any database change as ONE separate block, adding only. Never drop or wipe data, and never ask me to run the whole `schema.sql`. Every new synced table needs `server_updated_at`, the `touch_server_updated_at` trigger and a `(trader_id, server_updated_at, id)` index. It also needs row-level security turned on, with a policy that lets a trader read and change only their own rows. I will have the SQL checked and run before installing any build.
4. **BUILD** in small PRs, one at a time. Each PR: tests, `flutter analyze` clean, `dart format`, and a Greptile review. Fix anything scored 3/5 or lower, and get a fresh score after fixes. Only then tell me it's ready. Start the next PR only after I merge.
5. **RELEASE:** after the last PR, give me beginner steps to pull, build, and install on the tablet without losing unsynced data. Remind me to let every phone sync first.
6. **TEST:** use the `mobile-app-tester` skill to write a test plan for that release, with money/data-loss risks first, then offline sync, daily flows, PIN locks, edge cases (0.5 quantities, 100+ products, long names), small screens and the upgrade from old builds. Give me one test at a time in plain words, and I'll send screenshots.
7. **FIX:** turn every failed test into a bug report (title, severity, steps, expected vs actual), fix blockers first, then repeat from step 4.
8. **VERDICT:** end with "Ready for testers", "Ready with known issues" (list them) or "Not ready" (list blockers). Never call a build ready while a blocker remains.

Always push back if something I ask for is wrong for traders, too big, or should wait until after beta.

## Checking agents

Five subagents in `.claude/agents/` check the work: `money-checker`, `sync-checker`, `shop-checker`, `design-checker` and `safety-checker`. They report. Only the main agent changes code.

- **Each PR:** run only the checkers whose area changed, before saying it's ready.
- **Before each build:** run all five.
- **No live data:** checkers never get database access, keys or real customer data.
- **Findings:** each one needs severity, steps, expected, actual, and proof: the exact file and line, or a short test that fails, written outside the repository. No proof means it goes under "Not sure".
- **Severity:** *Blocker* is lost, doubled or wrong money or records, a way around the PIN, or an app that won't open. *Major* is a main job that fails. *Minor* is everything else.
- **Confirm first:** repeat each Blocker and Major yourself before fixing it, and add a test with the fix.
- **Limit:** at most 10 findings per checker, worst first. No new feature ideas.
- **Tell me once:** one short report with Ready for tablet tests, Ready with known issues, or Not ready. This doesn't replace the verdict in step 8. Say what only a real device can prove.
- Checkers don't replace CI, Greptile or my tablet tests.
