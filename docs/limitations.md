---
title: Scope and limitations
---

# Scope and limitations

## Runtime

ripr uses `fork` and CRuby's instruction-sequence loader, so it runs on CRuby on Linux and macOS. Start it before loading the source under test. Use `RIPR_LOADER=require` for the alternate loader, which rejects wrapped target `load` calls.

## What gets mutated

By default, ripr instruments ordinary methods, `define_method` blocks, and class-body lambdas and procs in memory. This includes the lambda passed to a Rails scope. The skipped-site list reports unsupported singleton receivers, detached heredoc interpolation, and `defined?` operands. Run `bundle exec ripr list mutants --skipped` to see them.

Use `--static` when a mutation must affect a value computed during loading. ripr then starts a fresh process with each supported load-time mutation already active. A failure while loading the application is an execution error.

## Test suites

Use deterministic, independent tests. Shared state, time, and thread ordering can invalidate cached observations. If a mutation site runs outside a tracked test after the project has loaded, such as in `before(:context)` or a background thread, ripr conservatively selects all tests. Use `--full` to bypass cached results, especially after changing external test data. A changed file in `test/` or `spec/` can also discard them, but not a file that Git ignores in a `log` or `tmp` directory or with the extension `.log`. The same applies to files other than Ruby code, such as locales and templates, in the top-level directories of the mutated files and in `bin`, `config`, `data`, `db`, `exe`, `locales`, and `templates`, and to `.env` files. ripr does not check files that Git ignores in these directories, SQLite databases, or files in `app/assets` and `app/javascript`. A changed environment variable also discards cached results, except for variables that shells, terminals, coding agents, and CI set anew for each session or run. If such a change prevents the reuse of all earlier results, a warning names the variables, files, and settings that changed. List variables that do not affect the tests in [`ignore_env`](configuration.md#keys).

After an edit of a test, ripr tests again only the mutations that tests in the edited file reach. An edit of `setup`, a helper method, or a constant repeats all mutations if the file can also change tests in other files: it runs other code when it loads, declares modules or shared examples, or declares a class that another file names. An edit of a shared file such as `test_helper.rb` also repeats all mutations. ripr does not notice a test that reads the source of other test files. Use `--full` after a change that affects such a test.

Instrumented code allocates more objects and runs more slowly. A test that counts allocations or measures time can fail in the baseline. Skip it in ripr with `skip "counts allocations" if defined?(Ripr)`, or continue without all failing tests with `--skip-failing-tests`.

ripr runs tests in forked processes, and Active Record opens a new connection in each of them. An in-memory SQLite database is empty there. Outside Rails, use a database file with `--jobs 1`.

ripr observes only the code that runs in the process of a test. When a test runs your code in another process, for example with `Open3`, `system`, or `fork`, the mutations of that code are reported as not reached. ripr names such tests in a warning. Add tests that call the same code directly.

Ractor is outside the supported scope. Tests that run instrumented code in a Ractor fail.
