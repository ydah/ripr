# Changelog

## Unreleased

- Compare tests by the mutations they kill with `--kill-matrix`.
- Print the test files that a change can affect with `ripr select-tests`.
- Require every mutation in chosen files to be detected with `critical` or `--critical`.
- Pass additional arguments from the GitHub Action with `args`.
- Run again after each change with `--watch`.
- Report mutations that a test detected before when the method has not changed.
- Limit large diffs with `--mutants-per-line`.
- Stop mutation tests after `--time-budget`, and finish the pending mutations in a later run.
- Keep finished results when a run is interrupted with Ctrl-C.
- Add `call_removal` to `--operators full`.
- Warn about acceptances that match no mutation.
- Keep reach maps usable when an edit changes the number of lines in a method. `--call-graph-reuse` also tolerates moved methods when the edit leaves the mutation sites unchanged.
- Split the baseline across workers outside Rails.
- Stop tests that loop endlessly before the timeout, and repeat other timeouts with a longer limit.
- Kill mutations faster by not formatting RSpec failures and by loading failure support once before workers start.
- Do not report surviving mutations as endless loops when the project does one-time work, such as loading a table, in the first test.
- Repeat endless loops for less time in projects with a heavy test.
- Stop endless loops earlier when a heavy test also covers the mutation.
- Run the baseline faster in suites with many tests or hot loops.
- Count a mutation as detected when the exception that fails the test cannot produce its message.
- Do not run the tests again at exit when the `boot` file requires `minitest/autorun` or `rspec/autorun`.
- Run the class-level hooks of minitest-hooks, such as `before_all` and `around_all`.
- Run instrumented code faster in files that lack the `frozen_string_literal` comment.
- Use far less memory and time on large suites. Test data is shared between mutants, so each fork stays fast, and slow forks no longer count as timeouts.
- Analyze large source files much faster.
- Name the missing gem when Minitest or RSpec cannot load one of its dependencies.
- Run on projects whose gemspec loads the library before ripr starts.
- Fail when no source file matches instead of reporting a score of 100, and warn about each path that matches nothing.
- Keep half of `--time-budget` for `--verify-killed`, which otherwise recorded no kills.
- Repeat a `--verify-killed` replay that times out, so load on the machine no longer turns kills into errors.
- Repeat failed `--verify-killed` replays while no other tests run, so tests that share files no longer turn kills into errors, and suggest `--jobs 1`.
- Replay only the tests that ran for a mutation with `--verify-killed`, which is faster and no longer reports errors from tests that did not run.
- Hide the options of ripr from tests that read `ARGV`.
- Find Minitest files named `test_*.rb` or `spec_*.rb` and Minitest specs in `spec/` without configuration.
- Say that test-unit is not supported, and suggest `--jobs 1` when tests that run in parallel may share files.
- Show the error when RSpec cannot load any spec file.
- Stop at once when part of the baseline times out, and name the option that allows more time.
- Reuse mutations that loop endlessly instead of running them again.
- Reuse more results with `--call-graph-reuse` in RSpec suites and after edits that add or remove expressions, and track calls faster.
- Keep running when a signal interrupts reading a worker's result.

## 0.3.0 — 2026-12-13

- Record reach maps on a base revision and select baseline tests from them with `--reach-map`, including from the GitHub Action.
- Split a run across CI jobs with `shard-plan`, `--shard`, and `merge`.
- Repeat the baseline with `--baseline-runs` to quarantine unstable tests.
- Add `range_endpoint`, `collection_query`, `collection_none`, `predicate_method`, `fetch_index`, `logical_assignment`, and `case_in` to `--operators full`.
- Mutate `define_method` blocks and class-body lambdas and procs, and list excluded sites with `ripr list mutants --skipped`.
- Reuse cached results for Rails and custom boots when startup inputs match.
- Suggest inputs for unreached integer comparisons, exact String comparisons, integer literal boundaries, and products that stay zero.
- Flag possibly equivalent mutations whose method exits match, and show observed return values as Ruby literals.
- Identify the tests that fail the baseline.
- Invalidate cached results when required Ruby files, test setup, symlinked boot helpers, or the inherited environment change.
- Count reclaimable macOS memory so `--jobs auto` is not capped at a few workers, and honor cgroup v2 memory limits.
- Skip mutations that cannot change behavior, such as `return_nil` on `initialize` and setters, endless range endpoints, duplicate rewrites, and negated `==` conditions.
- Report span columns in characters, skip literals inside patterns, and name methods in `Class.new`, `Struct.new`, and `Data.define` blocks after their constant.
- Keep worker results whose test output is not valid UTF-8, and select source paths containing glob characters literally.
- Fail `--threshold` on the unrounded score and reject invalid threshold and timeout settings.
- Fix diff-driven mutation testing for non-ASCII paths and comments in the C locale.
- Write phase timings, test counts, and cache hit rates with `--profile`.
- Prioritize previously killing tests within the test framework's ordering rules.
- Suggest operands that distinguish a comparison or arithmetic mutation from the original expression.
- Warm the parent process before forking and cap automatic worker counts by available memory.
- Avoid SQLite snapshot lock contention between Rails workers.
- Skip equivalent native array additions and subtractions with an empty right operand.
- Distinguish unchanged method exits from changed returns or exceptions missed by assertions.
- Group gaps by method and expose ranked diagnostics through agent JSON v2.
- Include an offline HTML viewer with a diagnostic stage filter.

## 0.2.0 — 2026-11-24

- Run mutation tests in Rails with isolated test databases or load a custom boot file.
- Keep Bootsnap enabled when using ripr's default loader.
- Opt into load-time mutations and an expanded operator profile.
- Select mutations covered by changed tests and reuse results using observed method dependencies.
- Verify kills on the original code and filter out mutants rejected by Sorbet or Steep.
- Use ripr from MCP clients over stdio.

## 0.1.0 — 2026-11-19

- Initial release.
