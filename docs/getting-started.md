---
title: Getting started
---

# Getting started

## Requirements

ripr runs on CRuby 3.3 or later on Linux or macOS. Your project needs a Minitest or RSpec suite that passes.

## Installation

Add ripr to your project's Gemfile and run `bundle install`.

```ruby
gem "ripr", "~> 0.10", group: :test, require: false
```

If your project also supports Ruby versions older than 3.3, keep ripr out of the main Gemfile, because `bundle install` would fail on these versions. Add a second Gemfile, for example `gemfiles/ripr.gemfile`:

```ruby
eval_gemfile "../Gemfile"
gem "ripr", "~> 0.10", require: false
```

Then select it with `BUNDLE_GEMFILE`:

```sh
export BUNDLE_GEMFILE=gemfiles/ripr.gemfile
bundle install
bundle exec ripr --full
```

## Your first run

Run a full mutation test from your project's root.

```sh
bundle exec ripr --full
```

ripr first runs your tests without mutations and records which tests reach each expression. It then runs the relevant tests against each mutation and prints a text report. See [Reading results](results.md) for what each verdict means.

## Testing a change

For everyday work, run against a Git reference.

```sh
bundle exec ripr --since origin/main
```

`--since` selects mutations on lines changed since the merge base, including staged, unstaged, and untracked source changes. Use `--scope method` to include every mutation in a touched method. The score and quality gates apply to the selected mutations.

Add `--include-tests-diff` to also select mutations reached by tests in changed files. ripr checks saved reach data for those files when available. A removed test file or a changed test helper can select the entire target.

## Configuring the project

Run `bundle exec ripr init` to generate `.ripr.yml`. ripr looks for source under `lib/` by default and detects Minitest or RSpec. Set the framework and test glob explicitly when needed.

```yaml
include: [lib/**/*.rb]
exclude: [lib/**/version.rb, lib/generators/**/templates/**/*]
framework: rspec
tests: "spec/**/*_spec.rb"
jobs: auto
```

Add `.ripr/` to `.gitignore`. It holds the result cache and reports. See [Configuration](configuration.md) for every setting.

## Next steps

- [Reading results](results.md) explains the verdicts and how to act on them.
- [Rails](rails.md) covers test databases and application boot.
- [Continuous integration](ci.md) shows GitHub Actions, sharding, and quality gates.
