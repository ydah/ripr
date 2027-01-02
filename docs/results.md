---
title: Reading results
---

# Reading results

ripr observes an unmodified test run, then runs the relevant tests against each mutation. A mutation is *killed* when a test fails. Every surviving mutation gets a verdict that tells you what to investigate next.

## Verdicts for surviving mutations

| Verdict | What happened | What to try |
| --- | --- | --- |
| `not_reached` | No test ran the expression. | Exercise the method and branch. |
| `not_infected` | Tests ran the expression, and the mutation left its value unchanged for the observed inputs. | Add a boundary case or another input. |
| `not_propagated` | The observed method exits stayed the same. | Try inputs that change the return value or exception. |
| `not_revealed` | A method exit changed and the covering tests passed. | Assert the observed change in the test shown. |
| `not_detected` | Tests passed and ripr could not reliably compare the method exits, or had no time left to do it. A warning gives the number of mutations without a comparison. | Check the return value and side effects for a missed assertion. |

## Other verdicts

| Verdict | Meaning | Score |
| --- | --- | --- |
| `killed` | A test failed with the mutation active. | Detected |
| `timeout` | The tests kept looping, exceeded the timeout, or used too much memory with the mutation active. | Detected |
| `error` | The run failed for a reason other than a test failure, such as a crash while loading. | Counted, not detected |
| `accepted` | The mutation is recorded as equivalent in `ripr.accepted.yml`. | Excluded |
| `static` | A load-time mutation that ripr did not run. Use `--static` to run supported ones. | Excluded |
| `invalid` | The mutated source does not parse, or a type checker rejects it. | Excluded |
| `pending` | The time budget ran out, `--mutants-per-line` left the mutation out, or the run was interrupted before the tests finished. | Excluded |

The mutation score is the share of detected mutations among the counted ones. With `pending` mutations, the score and `--threshold` cover only the mutations that were tested.

ripr stops a test that evaluates at least 100,000 instrumented expressions and 100 times as many as any baseline test. A test that evaluates fewer but still far more expressions than usual, and also exceeds a time limit based on its own duration, times out early. ripr repeats this and any other timeout once with three times the time limit, so that a busy machine does not count as a detected mutation. The repeated test stops early after 100 times its own baseline count plus twice the count of the heaviest baseline test.

ripr also stops a mutation when its worker uses more than a quarter of the memory that was available, or up to half with fewer than three workers. If the same tests use that much on the original code, ripr lifts this limit and repeats the mutation.

## Interrupting a run

Press Ctrl-C once while mutation tests run to stop them. ripr writes the reports for the finished mutations and exits with code 130. The next run reuses the finished results. Press Ctrl-C again to stop immediately.

A SIGTERM, which CI services and `timeout` send to stop a job, has the same effect, with exit code 143.

## Lost detection

When a mutation survives that a test detected in an earlier run, and its method has not changed, the report names that test:

```text
not infected lib/sample.rb:3:5 "age >= 18" → "age > 18" id=9c572228cf
  SampleTest#test_boundary detected this mutation before, and the method has not changed
```

Check whether a test change removed the case. `agent-v2` reports the name as `previously_killed_by`. To check changed tests in a pull request, combine `--since` with `--include-tests-diff`. The earlier run comes from `.ripr/snapshot.json`.

## Suggested inputs

Ages 20 and 10 produce the same results for `age >= 18` and `age > 18`. The text report shows the observed operands and suggests a pair that changes the result.

```text
not infected lib/sample.rb:5:5 "age >= 18" → "age > 18" id=9c572228cf
  observed: [[20,18],[10,18]]
  suggested inputs: [[18,18]]
  No sampled pair had equal operands.
```

Add age 18 to exercise the boundary. Rerun only that mutation with `bundle exec ripr --only 9c572228cf`.

The report also suggests a value when a mutation changes an integer that the code compares with a variable or with a call without arguments, such as `subtotal >= 1_000`. It does the same for `*`, `/`, and `%`, such as `seconds / 60`, if the tests used only values that give the same result. For a method that returns an object, it does so only if ripr recorded all values. For a mutation that swaps `&&` and `||`, it names the two operands. Add a test where only one of them is true. For a removed statement such as `return 0 if items.nil?`, it says if the condition never held in the tests.

## Reusing results

`.ripr/snapshot.json` has the results of the last run. ripr also keeps the results of the last eight combinations of source files, test files, and settings in `.ripr/scopes`. A run of `ripr lib/a.rb` therefore does not discard the results of `ripr lib`, but each combination tests its mutations itself the first time. A run with `--only` updates the selected mutations and keeps the other results. Delete `.ripr/snapshot.json` or use `--full` to start again.

## Verifying verdicts

When ripr cannot safely compare values during the baseline, it keeps the affected tests in the mutation run.

ripr runs each test that detects mutations alone on the original code, up to three times. If a test fails there, or fails in the baseline and passes when repeated, ripr treats it as unstable until its file changes. When only unstable tests detect a mutation, ripr runs the mutation up to two more times and counts it as detected only if they fail each time. The second time, no other tests run. If the test then also fails on the original code, the result is an execution error, because the test may need another test or find data that a test left behind. It does the same when a test fails with a system error such as `Errno::EEXIST`, because tests in different workers can use the same file or port. Outside `--rails`, this includes database errors about locks and duplicate values. `--full` ignores what earlier runs found out about unstable tests.

- `--verify-not-infected` runs the relevant tests against mutations classified as `not_infected`.
- `--verify-killed` replays the tests that ran for each detected mutation on the original code in a fresh worker. A replay that times out is repeated once with a longer limit. If a replay still fails, ripr runs the mutation and the replay again while no other tests run. A failed replay is then classified as an execution error.
- `--baseline-runs 2` repeats the baseline to detect changes in test outcomes, mutation reach, or infection. See [Command line](cli.md#execution).

## Equivalent mutations

Some mutations cannot change behavior. Accept one with a reason:

```sh
bundle exec ripr accept MUTANT_ID --reason "Why the documented behavior makes this equivalent"
```

Track `ripr.accepted.yml` in your project. A change to the method invalidates its acceptance. ripr warns about acceptances that match no mutation.

For source-level exclusions, use `ripr:disable-line` or `ripr:disable-next-line` with an operator and a reason.

```ruby
value >= limit # ripr:disable-line comparison -- The specification excludes the boundary
```

Run `bundle exec ripr list mutants --skipped` to see excluded mutation sites and their reasons without running tests.
