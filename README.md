<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <img alt="ripr" src="docs/assets/logo-light.svg" width="276">
  </picture>
</p>

<p align="center">
  Diff-driven mutation testing for Ruby that highlights untested code, missing test inputs, and gaps in assertions.
</p>

<p align="center">
  <a href="https://rubygems.org/gems/ripr"><img src="https://img.shields.io/gem/v/ripr?style=flat-square&amp;label=gem&amp;color=319e8c&amp;logo=rubygems&amp;logoColor=white" alt="RubyGems version"></a>
  <a href="https://rubygems.org/gems/ripr"><img src="https://img.shields.io/gem/dt/ripr?style=flat-square&amp;label=downloads&amp;color=4d69af" alt="Total RubyGems downloads"></a>
  <a href="ripr.gemspec"><img src="https://img.shields.io/badge/CRuby-3.3%2B-cc342d?style=flat-square&amp;logo=ruby&amp;logoColor=white" alt="CRuby &gt;= 3.3"></a>
  <a href="https://github.com/ydah/ripr/actions/workflows/main.yml"><img src="https://img.shields.io/github/actions/workflow/status/ydah/ripr/main.yml?style=flat-square&amp;branch=main&amp;label=CI" alt="CI status"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-356aa0?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://github.com/ydah/ripr/actions/workflows/codeql.yml"><img src="https://img.shields.io/github/actions/workflow/status/ydah/ripr/codeql.yml?style=flat-square&amp;branch=main&amp;label=CodeQL" alt="CodeQL status"></a>
  <a href="https://ydah.github.io/ripr/"><img src="https://img.shields.io/badge/documentation-reference-317a66?style=flat-square" alt="Documentation"></a>
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/changelog-history-626b80?style=flat-square" alt="Changelog"></a>
  <a href="https://github.com/ydah/ripr/issues"><img src="https://img.shields.io/github/issues/ydah/ripr?style=flat-square&amp;label=issues" alt="Open issues"></a>
</p>

<p align="center">
  <a href="https://ydah.github.io/ripr/"><strong>Reference manual</strong></a> ·
  <a href="https://ydah.github.io/ripr/getting-started.html">Getting started</a> ·
  <a href="https://ydah.github.io/ripr/cli.html">Command line</a> ·
  <a href="https://ydah.github.io/ripr/configuration.html">Configuration</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

## Installation

ripr requires CRuby 3.3 or later on Linux or macOS and a Minitest or RSpec suite. Add ripr to your project's Gemfile.

```ruby
gem "ripr", "~> 0.3", group: :test, require: false
```

## Quick start

Run a full mutation test from your project's root.

```sh
bundle exec ripr --full
```

For everyday changes, mutate only the lines changed since a Git reference.

```sh
bundle exec ripr --since origin/main
```

Run `bundle exec ripr init` to write a `.ripr.yml`, and add `.ripr/` to `.gitignore`.

## Reading the results

ripr observes an unmodified test run, then runs the relevant tests against each mutation. Each surviving mutation tells you what to investigate next.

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

## Documentation

The [reference manual](https://ydah.github.io/ripr/) covers:

- [Reading results](https://ydah.github.io/ripr/results.html), verification options, and accepting equivalent mutations
- [Rails](https://ydah.github.io/ripr/rails.html) applications and isolated test databases
- [Continuous integration](https://ydah.github.io/ripr/ci.html) with GitHub Actions, reach maps, sharding, and exit codes
- [Command line](https://ydah.github.io/ripr/cli.html) and [configuration](https://ydah.github.io/ripr/configuration.html) reference
- [Mutation operators](https://ydah.github.io/ripr/operators.html)
- [Reports and integrations](https://ydah.github.io/ripr/reports.html): HTML, JSON for coding agents, the agent skill, and the MCP server
- [Scope and limitations](https://ydah.github.io/ripr/limitations.html)

The manual's source lives in [`docs/`](docs).

## Development

```sh
bundle install
bundle exec rake test
bundle exec rubocop --cache false
gem build ripr.gemspec
```

Run `bundle exec ruby script/self_mutate.rb` to mutation-test ripr's Core.

## License

ripr is available under the [MIT License](LICENSE.txt).
