<h1 align="center">ripr</h1>

<p align="center">
  Diff-driven mutation testing for Ruby that highlights untested code, missing test inputs, and gaps in assertions.
</p>

<p align="center">
  <a href="https://rubygems.org/gems/ripr"><img alt="RubyGems version" src="https://img.shields.io/gem/v/ripr?label=RubyGems"></a>
  <a href="https://github.com/ydah/ripr/actions/workflows/main.yml"><img alt="Ruby CI" src="https://github.com/ydah/ripr/actions/workflows/main.yml/badge.svg?branch=main"></a>
  <a href="#installation"><img alt="CRuby 3.3 and later" src="https://img.shields.io/badge/CRuby-3.3%2B-CC342D"></a>
  <a href="LICENSE.txt"><img alt="MIT license" src="https://img.shields.io/badge/license-MIT-blue"></a>
</p>

<p align="center">
  <a href="#installation">Installation</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#reading-the-results">Results</a> ·
  <a href="#rails">Rails</a> ·
  <a href="#configuration">Configuration</a> ·
  <a href="#ci">CI</a>
</p>

## Installation

ripr requires CRuby 3.3 or later on Linux or macOS and a Minitest or RSpec suite. Add ripr to your project's Gemfile.

```ruby
gem "ripr", "~> 0.2", group: :test, require: false
```

## Quick start

Run a full mutation test from your project's root.

```sh
bundle install
bundle exec ripr --full
```

For everyday changes, run against a Git reference.

```sh
bundle exec ripr --since origin/main
```

`--since` selects mutations on lines changed since the merge base, including staged, unstaged, and untracked source changes. Use `--scope method` to include every mutation in a touched method. The score and quality gates apply to the selected mutations.

For deterministic, order-independent tests, run `bundle exec ripr reach-map` on the clean base revision, then run
`bundle exec ripr --since origin/main --reach-map .ripr/reach-map.json` on your branch. Use a map from a trusted run with the same Ruby, environment, and test and source settings, including `--rails` when needed. Rails selection requires matching SQLite snapshots. Ripr includes tests that make opaque observations and runs the full baseline when load inputs cannot be verified. Runs with `--reach-map` recompute mutation verdicts from the current baseline. Use a full baseline for dependencies outside the recorded Ruby calls and observed file operations.

Use `--reach-map-files 'test/models/*_test.rb'` only for files that register independently. Each matching file must be safe to omit without changing other tests' registration or behavior through shared hooks, helpers, or inspection of loaded files, test classes, or registries. Repeat the option to allow more paths. Ripr can skip eligible trailing files that only declare tests and repeat helper imports. It retries with all tests in a fresh process if the reduced baseline fails. Regenerate older maps to enable file skipping.

Add `--include-tests-diff` to select mutations reached by tests in changed files. ripr also checks saved reach data for those files when available. A removed test file or changed test helper can select the entire target.

## Rails

Run `bundle exec ripr --rails --since origin/main` from the application root. With no custom `include` setting, ripr selects Ruby files under `app/` and `lib/`. It sets the test environment, boots the application with instrumentation active, and gives each worker a clean copy of the test database. It runs with Spring disabled so the process loads the instrumented code. Keep any bootsnap setup in `config/boot.rb`.

Use `--boot FILE` for a different environment file. ripr also recognizes a conventional Rails application when you pass `--boot` alone. In other Ruby projects, `--boot` runs custom setup before loading tests.

Start with the test database prepared. SQLite uses file copies. PostgreSQL and MySQL require their dump and restore clients on `PATH` and test credentials that can create and drop isolated databases on the test server. Name server-backed test databases with a `test` component, such as `myapp_test`.

Set `RIPR_POSTGRESQL_TEMPLATE_CACHE=1` to reuse an eligible PostgreSQL worker template when the booted database matches. Use a direct or session-pooled PostgreSQL connection and a `pg_restore` client with `--restrict-key`. Databases with unlogged tables, populated materialized views, or extensions beyond `plpgsql` use a per-run copy.

PostgreSQL keeps a sealed `ripr_test_cache_*` database for each test database, project, and role. Drop the retained templates to reclaim disk space or before running `pg_upgrade`.

## Reading the results

ripr observes an unmodified test run, then runs relevant tests against each mutation. Each gap tells you what to investigate next.

| Result | What happened | What to try |
| --- | --- | --- |
| `not_reached` | No test ran the expression. | Exercise the method and branch. |
| `not_infected` | Tests ran the expression, and the mutation left its value unchanged for the observed inputs. | Add a boundary case or another input. |
| `not_propagated` | The observed method exits stayed the same. | Try inputs that change the return value or exception. |
| `not_revealed` | A method exit changed and the covering tests passed. | Assert the observed change in the test shown. |
| `not_detected` | Tests passed and ripr could not reliably compare the method exits. | Check the return value and side effects for a missed assertion. |

Ages 20 and 10 produce the same results for `age >= 18` and `age > 18`. The text report shows the observed operands and suggests a pair that changes the result.

```text
not infected lib/sample.rb:5:5 "age >= 18" → "age > 18" id=9c572228cf
  observed: [[20,18],[10,18]]
  suggested inputs: [[18,18]]
  No sampled pair had equal operands.
```

Add age 18 to exercise the boundary.

When ripr cannot safely compare values during the baseline, it keeps the affected tests in the mutation run. Use `--verify-not-infected` to run the relevant tests against mutations classified as `not_infected`.

Use `--verify-killed` to replay the selected tests on the original code in a fresh worker. A failed replay is classified as an execution error.

### Reports

The default report is text. Write an HTML report and its `mutation.json` data to `.ripr/report/` with `bundle exec ripr --reporter html`. Open `index.html` to filter by diagnostic stage in the offline viewer. A static table is available with JavaScript disabled.

For tools and coding agents, use `bundle exec ripr --since origin/main --reporter agent` to emit [JSON with a suggested action for each gap](schema/agent-v1.json). Keep `agent` as the only stdout reporter when piping JSON. Use `bundle exec ripr --only MUTANT_ID` to rerun a single mutation.

Use `--reporter agent-v2` for [the full diagnostic stages, method summaries, and weak-test ranking](schema/agent-v2.json). The text report and v2 both prioritize gaps by changed lines, absent covering tests, missed assertions, and public methods. Each condition adds one point. The v1 reporter remains available as `--reporter agent`.

The published v2 schema is stable. Consumers should accept additional optional fields.

Use `--profile` to write phase and worker timings in milliseconds, executed test counts, and cache hit rates to `.ripr/report/profile.json`. Diagnostic replays appear under `diagnosis`. Set `--report-dir` to change the destination. Interrupted workers have unknown test counts and are omitted from the tests-per-mutation average.

Install the [bundled agent skill](skills/mutation-test-loop/SKILL.md) with `bundle exec ripr init-skill`. The default destination is `.claude/skills/mutation-test-loop`. Use `--dir` to choose another directory.

To connect an MCP client, start `bundle exec ripr mcp` over stdio with the target project as its working directory. The `ripr_run` tool accepts an optional Git base, and `ripr_recheck` reruns a mutation by short ID.

### Equivalent mutations

Use `bundle exec ripr accept MUTANT_ID --reason "Why the documented behavior makes this equivalent"` to accept a mutation. Track `ripr.accepted.yml` in your project. A change to the method invalidates its acceptance.

For source-level exclusions, use `ripr:disable-line` or `ripr:disable-next-line` with an operator and a reason.

```ruby
value >= limit # ripr:disable-line comparison -- The specification excludes the boundary
```

## Configuration

Run `bundle exec ripr init` to generate `.ripr.yml`. ripr looks for source under `lib/` by default and detects Minitest or RSpec. Set the framework and test glob explicitly when needed.

```yaml
include: [lib/**/*.rb]
exclude: [lib/**/version.rb]
framework: rspec
tests: "spec/**/*_spec.rb"
jobs: auto
```

Use `bundle exec ripr --help` for CLI options and `bundle exec ripr list operators` for available mutations. CLI flags override file settings. Ignore `.ripr/` in Git. Use `--full` to bypass cached results, especially after changing external test data or environment variables.

Use `bundle exec ripr list mutants --skipped` to see excluded mutation sites and their reasons without running tests.

- `--jobs auto` uses the CPU count and caps it using available memory after boot on Linux and macOS. Pass `--jobs N` to use a fixed worker count.
- `--baseline-runs 2` repeats the baseline to detect changes in test outcomes, mutation reach, or infection. Ripr warns about unstable tests and validates the remaining tests before running mutations. Warnings list observed clock or random calls as clues. This mode bypasses the cache and verifies kills on the original code. Rails uses one worker to keep the test database and worker identity consistent.
- `--operators full` adds string, regexp, collection, safe-navigation, compound assignment, and `case` mutations. `--full` controls the execution scope.
- `--static` includes supported load-time mutations. ripr starts a fresh process with each mutation already active. A failure while loading the application is an execution error.
- `--call-graph-reuse` can retain results across method-body edits if the current baseline observations and the previously executed dependencies still match. It reruns the baseline after a source change and falls back to ordinary invalidation when dependency tracking is incomplete.
- `--boot` and `--rails` reuse cached results when observed startup inputs match. Rails can reuse results with isolated SQLite snapshots or with no database. External boot scripts, untracked startup operations, and server-backed databases require a fresh run.
- `--typecheck sorbet` or `--typecheck rbs` checks mutations in a temporary copy using `srb tc` or `steep check`. Install the selected checker in the project bundle and make sure the original project passes its check.

## CI

Prepare a shard plan once, then pass `.ripr/shard-plan.json` to each shard job.

```sh
bundle exec ripr shard-plan 2 --no-samples
bundle exec ripr --shard 1/2 --no-samples --report-dir .ripr/shard-1
```

Run the second shard with `--shard 2/2` and its own report directory. Use the same options, clean Git checkout, absolute project path, runtime, and test inputs for every job. Share plans from trusted runs. `--no-samples` keeps sampled application operands out of CI artifacts. Rails requires matching SQLite snapshots and uses one worker per shard. Collect each report directory's `shard.json` for aggregation.

Download the plan and all result fragments in the merge job. Use `--threshold` or `--fail-on-survived` on `merge` to gate the combined result.

```sh
bundle exec ripr merge .ripr/shard-1/shard.json .ripr/shard-2/shard.json --reporter agent-v2 --reporter json
```

The [shard matrix workflow](.github/workflows/shard-transport.yml) passes the plan and fragments as artifacts within one run.

When `--include-tests-diff` finds changed tests, sharding selects all candidate mutations so it includes coverage removed by the edit.

For a pull request workflow on GitHub Actions, fetch history for the merge base and install your project's bundle.

```yaml
steps:
  - uses: actions/checkout@v6
    with:
      fetch-depth: 0
  - uses: ruby/setup-ruby@v1
    with:
      ruby-version: "3.3"
      bundler-cache: true
  - run: bundle exec ripr --since origin/main --reporter text --reporter github
```

The `github` reporter adds annotations for surviving mutations. The [composite action](action.yml) also caches `.ripr/snapshot.json`. After establishing a baseline, add `--fail-on-survived` or `--threshold 80` to enforce a quality gate.

For suites whose tests can run independently, use `reach-map: record` in the action on default-branch pushes or a schedule. In the `pull_request` workflow, set `reach-map: use` and `reach-map-workflow` to the recording workflow's filename. Give the PR job `actions: read` and use the same runner type, Ruby, and bundle setup in both jobs. The action uses a reach map from a successful run for the exact merge base when one is available, and runs the ordinary baseline on a miss.

Both modes keep the Ruby, Bundler, locale, and workspace environment and drop other variables. Set the same space-separated `reach-map-env` list in both workflows for additional inputs such as `RAILS_ENV` or project-specific test settings. The CLI checks the full resulting environment before using the map.

| Exit code | Meaning |
| --- | --- |
| 0 | Run completed and any requested quality gates passed. |
| 1 | Invalid arguments or configuration. |
| 2 | A quality gate failed. |
| 3 | Internal execution error. |
| 4 | Baseline tests failed. |

Timeouts count as detected mutations. Errors remain in the score denominator. Accepted, static, and invalid mutations are excluded.

## Scope and limitations

ripr uses `fork` and CRuby's instruction-sequence loader. Start it before loading the source under test. Use `RIPR_LOADER=require` for the alternate loader, which rejects wrapped target `load` calls.

By default, ripr instruments ordinary methods, `define_method` blocks, and class-body lambdas and procs in memory. This includes the lambda passed to a Rails scope. The skipped-site list reports unsupported singleton receivers, detached heredoc interpolation, and `defined?` operands.

Use deterministic, independent tests. Shared state, time, and thread ordering can invalidate cached observations. If a mutation site runs outside a tracked test, ripr conservatively selects all tests. Use `--static` when the mutation must affect a value computed during loading. Ractor is outside the supported scope.

## Development

```sh
bundle install
bundle exec rake test
bundle exec rubocop --cache false
gem build ripr.gemspec
```

Run `bundle exec ruby script/self_mutate.rb` to mutation-test ripr's Core. The project is licensed under the [MIT License](LICENSE.txt).
