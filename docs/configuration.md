---
title: Configuration
---

# Configuration

ripr reads `.ripr.yml` from the project root. Every key is optional, and command-line flags override file settings. Run `bundle exec ripr init` to write a starter file.

```yaml
include: [lib/**/*.rb]
exclude: [lib/**/version.rb, lib/generators/**/templates/**/*]
framework: auto
tests: "spec/**/*_spec.rb"
scope: node
jobs: auto
operators: default
arid_callees: [logger.*, puts, pp, warn]
thresholds:
  high: 80
  low: 60
  break: 70
timeout:
  factor: 2.0
  base_ms: 1000
samples: true
```

## Keys

| Key | Default | Description |
| --- | --- | --- |
| `include` | `[lib/**/*.rb]` | Source globs to mutate. With `rails: true` and no `include`, `app/**/*.rb` is added. |
| `exclude` | `[lib/**/version.rb, lib/generators/**/templates/**/*]` | Source globs to skip. |
| `critical` | none | Source globs where every mutation must be detected or accepted. Same as `--critical`. See [Critical files](ci.md#critical-files). |
| `framework` | `auto` | `auto`, `minitest`, or `rspec`. `auto` chooses RSpec when `spec/**/*_spec.rb` files exist and `rspec-core` is available. |
| `tests` | detected | A test glob or a list of globs. RSpec defaults to `spec/**/*_spec.rb`. Minitest uses the first of `test/**/*_test.rb`, `test/**/{test,spec}_*.rb`, and `spec/**/*_spec.rb` that matches. |
| `scope` | `node` | `node` mutates changed lines. `method` mutates every site in a touched method. |
| `jobs` | `auto` | Worker count, or `auto` for the CPU count capped by available memory. |
| `operators` | `default` | `default`, `full`, or a list of [operator names](operators.md). |
| `arid_callees` | `[logger.*, puts, pp, warn]` | Call patterns whose statements are not removed by `statement_removal`. Patterns use `File.fnmatch` syntax. |
| `thresholds.high` | `80` | Score at or above which the HTML report marks a file as good. |
| `thresholds.low` | `60` | Score below which the HTML report marks a file as poor. |
| `thresholds.break` | none | Fail with exit code 2 below this score. Same as `--threshold`. |
| `timeout.factor` | `2.0` | Multiplier applied to the estimated test duration. |
| `timeout.base_ms` | `1000` | Milliseconds added to each mutation's timeout. |
| `samples` | `true` | Record sampled operand values for suggested inputs. Same as the inverse of `--no-samples`. |
| `boot` | none | File to load before the tests. |
| `rails` | `false` | Boot a Rails application with isolated test databases. Turned on automatically when `boot` is set in a conventional Rails application. |
| `static` | `false` | Run supported load-time mutations. |
| `typecheck` | none | `sorbet` or `rbs`. |
| `skip_failing_tests` | `false` | Continue without the tests that fail in the baseline. Same as `--skip-failing-tests`. |
| `ignore_env` | none | Names of environment variables that do not affect the tests, such as `[BUILD_LABEL, "MY_TOOL_*"]`. A change of these variables does not discard cached results. Patterns use `File.fnmatch` syntax. |

Unknown keys are rejected so that typos fail fast.

## Ignoring files

Ignore `.ripr/` in Git. It holds the result cache, reports, reach maps, and shard plans. Track `ripr.accepted.yml`, which records [accepted equivalent mutations](results.md#equivalent-mutations).

The first run in a new Git worktree starts with the results of the main worktree. It runs the tests again on the original code, because files that Git ignores can differ, and then reuses the results of mutations if the tests run the same code with the same values as before. Runs with `--boot` or `--rails` do not share results between worktrees.

## Inline exclusions

Accept mutations on one line with a comment. List operators separated by spaces or commas, or none to cover every operator. The text after `--` is recorded as the reason.

```ruby
value >= limit # ripr:disable-line comparison -- The specification excludes the boundary

# ripr:disable-next-line return_nil -- Callers ignore the return value
notify(user)
```
