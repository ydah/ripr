---
title: Reports and integrations
---

# Reports and integrations

Choose reporters with `--reporter`. Repeat the option to write several reports in one run. File reports go to `.ripr/report/` unless you set `--report-dir`.

| Reporter | Output |
| --- | --- |
| `text` | Human-readable report on stdout. The default. |
| `github` | GitHub Actions annotations for surviving mutations. |
| `html` | Offline HTML viewer at `index.html`, with its data in `mutation.json`. |
| `json` | `mutation.json` in the [mutation-testing-elements](https://github.com/stryker-mutator/mutation-testing-elements) schema. |
| `agent` | JSON on stdout with a suggested action for each gap. |
| `agent-v2` | JSON on stdout with diagnostic stages, method summaries, and weak-test ranking. |

## HTML

```sh
bundle exec ripr --reporter html
```

Open `.ripr/report/index.html` to filter by diagnostic stage. A static table is available with JavaScript disabled.

## Agent JSON

For tools and coding agents, emit JSON with a suggested action for each gap. Keep an agent reporter as the only stdout reporter when piping JSON.

```sh
bundle exec ripr --since origin/main --reporter agent-v2
```

`agent-v2` follows the [published v2 schema](https://github.com/ydah/ripr/blob/main/schema/agent-v2.json), which is stable. Consumers should accept additional optional fields. The text report and v2 both list mutations of integers and strings after the others. Within each part, they prioritize gaps by changed lines, absent covering tests, missed assertions, and public methods. Each condition adds one point.

The original [v1 schema](https://github.com/ydah/ripr/blob/main/schema/agent-v1.json) remains available as `--reporter agent`.

Rerun a single mutation by ID after changing a test:

```sh
bundle exec ripr --only MUTANT_ID --reporter agent-v2
```

## Comparing tests

`--kill-matrix` runs every relevant test for each mutation and lists tests that:

- kill no mutation
- kill only mutations that one other test also kills
- kill exactly the same mutations as another test

The `text` reporter prints the lists, and `agent-v2` adds them as `kill_matrix`. ripr leaves out a test when a mutation it reaches timed out, failed with an error, or was not tested.

Treat the lists as candidates for review. Mutations do not cover everything that a test checks, and two tests with the same kills can document different requirements.

## Finding unnecessary code

A removal that no test notices is either untested behavior or code that nothing needs. List these removals with:

```sh
bundle exec ripr --operators statement_removal,call_removal
```

Ignore `not_reached` entries, because no test ran that code. For the others, check whether the specification requires the code. Add a test if it does, or delete the code if it does not.

## Agent skill

ripr bundles a skill that teaches coding agents to work through gaps. Install it with:

```sh
bundle exec ripr init-skill
```

The default destination is `.claude/skills/mutation-test-loop`. Use `--dir` to choose another parent directory.

## MCP server

Connect an MCP client by starting `bundle exec ripr mcp` over stdio with the target project as its working directory.

| Tool | Description |
| --- | --- |
| `ripr_run` | Run mutation tests. Pass a Git base as `since`, or source files as `paths`, for example `["lib/price.rb:10-20"]`. Omit both to run the full suite. |
| `ripr_recheck` | Recheck one mutation by its short ID from the report. |

## Profiling

`--profile` writes phase and worker timings in milliseconds, executed test counts, and cache hit rates to `profile.json` in the report directory. Repeated timeouts and replays of kills appear under `verification`, and diagnostic replays under `diagnosis`. Interrupted workers have unknown test counts and are omitted from the tests-per-mutation average.
