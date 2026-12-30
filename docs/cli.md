---
title: Command line
---

# Command line

```text
ripr [COMMAND] [options] [PATHS...]
```

`PATHS` limits the run to the given source files or directories. Add a line or a range to a file to select only the mutations there, for example `lib/price.rb:12` or `lib/price.rb:10-20`. Passing a single project directory that contains `test/` or `spec/` runs ripr from that directory. Command-line flags override settings from `.ripr.yml`.

## Commands

| Command | Description |
| --- | --- |
| `run` | Run mutation tests. This is the default when no command is given. |
| `list mutants` | Print the planned mutations without running tests, one per line. The number of mutations goes to stderr. Add `--skipped` to list excluded sites and their reasons. |
| `list operators` | Print the available operators. Combine with `--operators full` to include the extended set. |
| `init` | Write a starter `.ripr.yml`. Fails if the file already exists. |
| `accept ID` | Record a mutation as equivalent in `ripr.accepted.yml`. Requires `--reason`. |
| `reach-map` | Record a reach map at `.ripr/reach-map.json` on the current revision. See [Reach maps](ci.md#reach-maps). |
| `select-tests` | Print the test files that a change can affect, one per line. Requires `--since` and a reach map. See [Selecting tests](ci.md#selecting-tests). |
| `shard-plan TOTAL` | Run the baseline once and write a plan for `TOTAL` shards. See [Sharding](ci.md#sharding). |
| `merge FILES...` | Combine shard results into one report and apply quality gates. |
| `init-skill` | Install the bundled agent skill. The default destination is `.claude/skills/mutation-test-loop`. `--dir DIR` installs it under `DIR/mutation-test-loop`. |
| `mcp` | Start an MCP server over stdio for the current project. See [Reports and integrations](reports.md#mcp-server). |

## Selecting mutations

`--since REF`
: Mutate lines changed since the merge base with `REF`, including staged, unstaged, and untracked source changes.

`--scope SCOPE`
: `node` (default) selects mutations on changed lines. `method` selects every mutation in a touched method.

`--include-tests-diff`
: Also select mutations reached by tests in changed files. Requires `--since`.

`--operators LIST`
: `default`, `full`, or a comma-separated list of operator names. See [Mutation operators](operators.md).

`--only IDS`
: Run only the mutations with these comma-separated IDs.

`--static`
: Run supported load-time mutations in a fresh process each.

`--full`
: Bypass cached results and run every mutation. Overrides `--since`.

## Tests

`--framework FRAMEWORK`
: `auto` (default), `minitest`, or `rspec`.

`--tests GLOB`
: Test files to load. Repeat the option to add more patterns.

`--boot FILE`
: Load this file before the tests. See [Rails](rails.md#custom-boot-files).

`--rails`
: Boot a Rails application with isolated test databases. See [Rails](rails.md).

`--seed N`
: Seed for test ordering. Defaults to `0`.

## Execution

`-j`, `--jobs N|auto`
: Number of workers. `auto` uses the CPU count and caps it using available memory after boot on Linux and macOS.

`--timeout-factor F`
: Multiplier applied to the estimated duration of each mutation's tests. Defaults to `2.0`.

`--timeout-base MS`
: Milliseconds added to every mutation's timeout. Defaults to `1000`. The baseline timeout is at least 600000.

`--watch`
: Run again after each change until you press Ctrl-C. In a Git repository, ripr checks uncommitted changes by default, as with `--since HEAD --include-tests-diff`. Use `--since main` to check the whole branch. Files that Git ignores do not trigger a run.

`--mutants-per-line N`
: Test at most `N` mutations on each source line. ripr prefers operators in the order that `ripr list operators` prints. The other mutations are `pending` unless a cached result exists. Mutations in [critical files](ci.md#critical-files) and in `--only` always run. Cannot be combined with `--shard`.

`--time-budget SECONDS`
: Stop mutation tests this many seconds after the baseline. The mutations that are running or waiting then are `pending`, and a later run tests them. With `--verify-killed` or `--baseline-runs`, the second half of the budget is for verification. Cannot be combined with `--shard`.

`--baseline-runs N`
: Repeat the baseline to detect changes in test outcomes, mutation reach, or infection. ripr warns about unstable tests and validates the remaining tests before running mutations. Warnings list observed clock or random calls as clues. This mode bypasses the cache and verifies kills on the original code.

`--skip-failing-tests`
: Continue without the tests that fail in the baseline, and list them in a warning. Use it when a few tests cannot run in instrumented code, for example because they measure time or use Ractor. Cannot be combined with `--shard`, `--shard-plan`, `--reach-map`, or `--baseline-runs`.

`--verify-killed`
: Replay the killing tests on the original code in a fresh worker. A failed replay is repeated while no other tests run, and becomes an execution error if it fails again.

`--verify-not-infected`
: Run the relevant tests against mutations classified as `not_infected`.

`--kill-matrix`
: Run every relevant test for each mutation instead of stopping at the first failure, and compare the tests by the mutations they kill. See [Comparing tests](reports.md#comparing-tests).

`--typecheck CHECKER`
: `sorbet` or `rbs`. Check mutations in a temporary copy with `srb tc` or `steep check` and mark rejected ones as invalid. The original project must pass its check.

`--no-call-graph-reuse`
: Test all mutations again after each edit of a source file. By default, after an edit inside a method, reuse the results of the mutations whose tests did not run that method. An edit of code outside method bodies, or tests that start other processes, repeat the mutations as usual. An edit of a comment on its own line does not, unless your code or tests read line numbers, for example with `__LINE__` or `caller`. Tests that read your source files as text are not detected, so use this option with them.

`--reach-map FILE`
: Select baseline tests for `--since` using a trusted reach map.

`--reach-map-files GLOB`
: Allow matching independent test files to be skipped. Repeatable. Requires `--reach-map`.

`--shard INDEX/TOTAL`
: Run one slice of a shard plan.

`--shard-plan PATH`
: Path to the shard plan. Defaults to `.ripr/shard-plan.json`.

`--dry-run`
: Plan mutations without running them.

## Output and gates

`--reporter NAME`
: `text` (default), `github`, `html`, `json`, `agent`, or `agent-v2`. Repeat to use several. See [Reports and integrations](reports.md).

`--report-dir DIR`
: Where file reports go. Defaults to `.ripr/report`.

`--no-samples`
: Leave sampled operand values out of reports and artifacts.

`--profile`
: Write phase and worker timings to `profile.json` in the report directory.

`--threshold N`
: Exit with code 2 when the mutation score is below `N`.

`--critical GLOB`
: Exit with code 2 when a mutation in a matching file is neither detected nor accepted. Repeatable. See [Critical files](ci.md#critical-files).

`--fail-on-survived`
: Exit with code 2 when any selected mutation survives.

## Other options

| Option | Used with | Description |
| --- | --- | --- |
| `--reason TEXT` | `accept` | Why the mutation is equivalent. |
| `--skipped` | `list mutants` | List excluded sites with reasons. |
| `--dir DIR` | `init-skill` | Parent directory for the skill. |
| `--force` | `init-skill` | Overwrite a modified skill file. |
| `--version` | | Print the version. |
| `-h`, `--help` | | Print usage. |

## Environment variables

| Variable | Description |
| --- | --- |
| `RIPR_LOADER=require` | Use the alternate loader. It rejects wrapped target `load` calls. |
| `RIPR_POSTGRESQL_TEMPLATE_CACHE=1` | Reuse an eligible PostgreSQL worker template. See [Rails](rails.md#postgresql-template-cache). |
| `RIPR_DEBUG` | Print backtraces for internal errors. |
