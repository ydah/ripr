---
title: Continuous integration
---

# Continuous integration

## GitHub Actions

For a pull request workflow, fetch history for the merge base and install your project's bundle.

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

The `github` reporter adds annotations for surviving mutations. After establishing a baseline, add `--fail-on-survived` or `--threshold 80` to enforce a quality gate.

## Composite action

The repository's [composite action](https://github.com/ydah/ripr/blob/main/action.yml) runs ripr and caches `.ripr/snapshot.json`. It saves the results also when a quality gate fails. A later run reuses them while no source file changes. After an edit of a test, ripr tests again only the mutations that tests in the edited file reach. After an edit of a source file, it tests all selected mutations again.

```yaml
- uses: ydah/ripr@main
  with:
    since: origin/main
    threshold: "80"
```

| Input | Default | Description |
| --- | --- | --- |
| `path` | `.` | Project directory, with Ruby and bundle already installed. |
| `since` | `origin/main` | Git reference used to select changed source lines. Requires checkout `fetch-depth: 0`. |
| `fail-on-survived` | `false` | Fail when selected mutants survive. |
| `threshold` | | Optional minimum mutation score. |
| `args` | | Additional ripr arguments separated by whitespace, such as `--time-budget 600 --mutants-per-line 2`. Quotes and wildcards are passed on unchanged. |
| `reach-map` | | `record` or `use` to opt into reach maps. |
| `reach-map-workflow` | | Filename of the workflow that records base reach maps. Required in `use` mode. |
| `reach-map-env` | | Space-separated additional environment variable names available to the reach-map workload. |

## Reach maps

A reach map records which tests reach which code on a clean base revision. On a branch, ripr uses it to run only the baseline tests the change needs. Use reach maps for suites whose tests can run independently.

```sh
# On the clean base revision
bundle exec ripr reach-map
# On your branch
bundle exec ripr --since origin/main --reach-map .ripr/reach-map.json
```

Use a map from a trusted run with the same Ruby, environment, and test and source settings, including `--rails` when needed. Rails selection requires a matching SQLite or PostgreSQL database. ripr includes tests that make opaque observations and runs the full baseline when load inputs cannot be verified. Runs with `--reach-map` recompute mutation verdicts from the current baseline. Use a full baseline for dependencies outside the recorded Ruby calls and observed file operations.

Use `--reach-map-files 'test/models/*_test.rb'` only for files that register independently. Each matching file must be safe to omit without changing other tests' registration or behavior through shared hooks, helpers, or inspection of loaded files, test classes, or registries. Repeat the option to allow more paths. ripr can skip eligible trailing files that only declare tests and repeat helper imports. It retries with all tests in a fresh process if the reduced baseline fails. Regenerate older maps to enable file skipping.

With the composite action, set `reach-map: record` on default-branch pushes or a schedule. In the `pull_request` workflow, set `reach-map: use` and `reach-map-workflow` to the recording workflow's filename. Give the pull request job `actions: read` and use the same runner type, Ruby, and bundle setup in both jobs. The action uses a reach map from a successful run for the exact merge base when one is available, and runs the ordinary baseline on a miss.

Both modes keep the Ruby, Bundler, locale, and workspace environment and drop other variables. Set the same space-separated `reach-map-env` list in both workflows for additional inputs such as `RAILS_ENV` or project-specific test settings. The CLI checks the full resulting environment before using the map.

### Selecting tests

`select-tests` uses the reach map to print the test files that a change can affect, without loading the tests. Use it to run your ordinary tests faster:

```sh
bundle exec rspec $(bundle exec ripr select-tests --since origin/main)
```

It reads `.ripr/reach-map.json` unless you pass `--reach-map`. When the map cannot show that fewer files are enough, for example after a change outside a method body, ripr prints every test file and gives the reason on stderr.

## Critical files

A project-wide score hides where the gaps are. For code such as permission checks or money calculations, require that every mutation is detected or accepted with a reason:

```yaml
critical:
  - app/policies/**/*.rb
```

ripr exits with code 2 when a mutation in these files survives, fails with an error, or is still `pending`. The `text` report lists them first, and the `github` reporter marks them as errors. Only selected mutations count, so `--since` checks the changed code. Patterns follow the same rules as `exclude`, and a pattern that matches no file is an error.

## Sharding

Prepare a shard plan once, then pass `.ripr/shard-plan.json` to each shard job.

```sh
bundle exec ripr shard-plan 2 --no-samples
bundle exec ripr --shard 1/2 --no-samples --report-dir .ripr/shard-1
bundle exec ripr --shard 2/2 --no-samples --report-dir .ripr/shard-2
```

Use the same options, clean Git checkout, absolute project path, runtime, and test inputs for every job. Share plans from trusted runs. `--no-samples` keeps sampled application operands out of CI artifacts. Rails requires a matching SQLite or PostgreSQL database and uses one worker per shard. Collect each report directory's `shard.json` for aggregation.

ripr cannot track some inputs of a test, such as a file outside the fixtures or another process. Each shard job runs these tests again without mutations, and stops when a test fails or reaches other code than in the plan.

Download the plan and all result fragments in the merge job. Use `--threshold` or `--fail-on-survived` on `merge` to gate the combined result.

```sh
bundle exec ripr merge .ripr/shard-1/shard.json .ripr/shard-2/shard.json --reporter agent-v2 --reporter json
```

The [shard matrix workflow](https://github.com/ydah/ripr/blob/main/.github/workflows/shard-transport.yml) passes the plan and fragments as artifacts within one run.

When `--include-tests-diff` finds changed tests, sharding selects all candidate mutations so it includes coverage removed by the edit.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Run completed and any requested quality gates passed. |
| 1 | Invalid arguments or configuration. |
| 2 | A quality gate failed. |
| 3 | Internal execution error. |
| 4 | Baseline tests failed. |
| 130 | Interrupted with Ctrl-C. The reports cover the finished mutations. |
| 141 | The program that reads the output, such as `head`, ended first. |
| 143 | Stopped with SIGTERM, for example by a CI service. The reports cover the finished mutations. |

Timeouts count as detected mutations. Errors remain in the score denominator. Accepted, static, invalid, and pending mutations are excluded.
