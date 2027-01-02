# Changelog

## Unreleased

### Added

- The report suggests an input for a changed integer in a multiplication, a division, or a remainder, such as `60` in `seconds / 60`, if the tests used only values that give the same result.
- The suggestions for changed integers also work in methods that return objects, where ripr cannot compare the method exits.
- For a removed statement such as `return 0 if items.nil?`, the report says if its condition was never true in the tests. Before, it had no hint or called the mutation possibly equivalent.

### Fixed

- ripr reuses the earlier results if a program, such as an editor or an MCP client, starts it in the project but leaves another directory in `PWD`. This also applies to `ripr DIR`.
- Variables that VS Code, terminals, and shell prompts set for each window or session, such as `VSCODE_GIT_IPC_HANDLE` and `GNOME_TERMINAL_SCREEN`, no longer discard the earlier results.

## 0.16.0 — 2027-01-01

### Added

- ripr tests mutations in the interpolations of heredocs, such as `#{limit > 10 ? limit : 10}` in a SQL query or the text of a mail. Before, it excluded them with a warning.
- For a surviving mutation that swaps `&&` and `||`, the report says which test can detect it: one where only one of the two operands is true.
- The report suggests an input for a changed integer that the code compares with a call, such as `1_000` in `subtotal >= 1_000`. Before, it did so only for variables.

### Changed

- After an edit of a method that contains a heredoc, ripr reuses the results of the other methods. Before, such an edit made it test the whole project again, and every other edit made it test the methods with heredocs again.
- After an edit of a comment outside of a method, ripr reuses the earlier results. Before, it tested the whole project again.
- The text report shortens long code around the changed part, and lists only the first five tests without a recorded kill. The other formats still have everything.

### Fixed

- In a method such as `def label = <<~TEXT`, the text of the heredoc now belongs to the method. An edit of the text makes the acceptances of the method stale, and `--scope method` selects the method.

## 0.15.0 — 2026-12-30

### Changed

- ripr analyzes the source files in several processes, up to `--jobs`. Each run of a large project starts faster, also when it reuses all earlier results.

### Fixed

- After an edit of a test, the report names a condition that now always has the same value, instead of calling the mutation possibly equivalent. Before, this needed `--full`.
- The `case_when` operator no longer stops ripr with an error at a condition such as `when 0x80` or `when 0b1`.

## 0.14.0 — 2026-12-30

### Added

- The `ripr_run` tool of the MCP server accepts `paths`, for example `["lib/price.rb:10-20"]`, so that an agent can test only the code that it changed. The bundled skill describes this selection too.

### Changed

- A run of other lines in the same file, such as `lib/price.rb:20` after `lib/price.rb:12`, does not run the whole test suite again if nothing changed.

### Fixed

- A surviving mutation keeps its diagnosis, such as "the changed return value is not checked", after an edit of an unrelated method. Before, the next run showed it as a survivor without a reason.
- The report no longer says that a condition was always true or always false if the tests saw both values. It now also names the conditions that were always false.

## 0.13.0 — 2026-12-30

### Added

- `ripr lib/price.rb:12` and `ripr lib/price.rb:10-20` test only the mutations on these lines. A location from the output of ripr, such as `lib/price.rb:12:5`, also works.

### Changed

- A misspelled operator, reporter, or configuration key gives a suggestion. A run without any mutations to test now says so.

### Fixed

- A worker with an endless loop no longer runs forever after ripr itself is killed, for example when memory runs out. The system ends it after about one minute of CPU time, or later if the timeout is longer than 6 seconds.

## 0.12.2 — 2026-12-30

### Fixed

- Suggested inputs no longer include values that a multiplied operand cannot have. For example, ripr suggested a right operand of 100 for `100 > count * 60`.
- A change of a `.env` file or of a data file in `db`, such as `db/structure.sql`, discards cached results.

## 0.12.1 — 2026-12-29

### Fixed

- A change of a data file that the code reads, such as `config/locales/en.yml`, a template, or `lib/limits.json`, discards cached results. Before, ripr reported the results from before the change.

## 0.12.0 — 2026-12-29

### Added

- `ignore_env` in `.ripr.yml` lists environment variables that do not affect the tests. A change of these variables does not discard cached results. The warning about changed inputs mentions this setting.

### Fixed

- `shard-plan` works when a test file or helper calls `Dir.glob` with a block while it loads, for example to load all support files. It stopped with an error before.
- After an update of `Gemfile.lock` by Bundler, only the next run repeats all mutations. If the gems were in a directory such as `vendor/bundle`, the run after it also repeated them.
- An RSpec status file in `spec/`, such as `spec/examples.txt`, and ignored logs and temporary files in the test directories no longer discard cached results. Before, all mutations ran again after each run of `rspec`, or in every run if the tests wrote a log. `shard-plan` and `reach-map` also work if the tests write such a log.
- A run in a coding agent and a run in a terminal reuse the results of each other.

## 0.11.0 — 2026-12-29

### Added

- If ripr cannot reuse any earlier result, a warning names what changed, such as an environment variable, `Gemfile.lock`, a test helper, or a setting. The values are not shown.

### Changed

- Runs with many surviving mutations are faster. In a sample project with 1,785 mutations, a complete run takes about 30% less time. Each worker process repeated work that ripr now does once.

### Fixed

- In a directory whose path has non-ASCII characters, ripr explains that it needs a UTF-8 locale if the locale is `C`. It stopped with an internal error before.

## 0.10.0 — 2026-12-29

### Added

- The first run in a new Git worktree reuses the results of the main worktree. It runs the tests again on the original code first. This also works after you move or copy the project directory. Runs with `--boot` or `--rails` are not included.

### Fixed

- `shard-plan` works when a test file opens a fixture with a block while it loads, as `YAML.load_file` does, or makes a temporary directory. It stopped with an error before. A test that opens a fixture in this way no longer runs again in each shard.

## 0.9.0 — 2026-12-29

### Changed

- After `ripr merge`, the next run reuses the results that an edit cannot change, as after a run without shards. It repeated all mutations before.
- `select-tests` is faster, because it no longer plans the mutations.
- ripr keeps the results when you select other files, tests, or settings and then return. `--only` updates the selected mutations and keeps the other results. Each of these runs discarded all other results before.
- `ripr list mutants` and `--dry-run` print only the mutations. The number of mutations goes to stderr. They printed a score of 100% before, although no mutation ran.
- Runs whose stderr is not a terminal print a line at the start and for each tenth of the mutations.
- `return_nil` skips a method that ends with a call of a method that always raises an exception, with `exit`, `abort`, or `throw`, or with a loop without `break`. It also skips a last expression that is always `nil`, such as `raise ... unless value` or `puts value`. No test could detect these mutations.
- `statement_removal` keeps the first `value = nil` of a variable, because Ruby sets the variable to `nil` also without it.
- Mutations of integers such as `0o755` and `0xff` use the same base as the original.
- With `--boot` or `--rails`, a gem that looks up the instructions of its own methods no longer prevents the reuse of results. The warning about an operation that does prevent it names the line in the gem.
- The first line of the text report also has the number of timeouts and errors, which are a part of the score.
- If the time budget ends before ripr compares the method exits, a warning gives the number of these mutations, and the hint of each one says so.
- Error messages of verified mutations have at most 300 characters.
- The text report prints the mutations of one expression on one line. Mutations of integers and strings come after the others.
- ripr warns about new untracked files that remain after a run, including files that Git ignores. A mutation can create such files.
- If the condition around a mutation had the same value in all tests, the hint asks for a test with the other value. It suggested an equivalent mutation before.

### Fixed

- `shard-plan` and `reach-map` work when a test loads a Ruby file that it wrote to a temporary directory. They stopped with an error before. If a file of the project changes, the error of `shard-plan` names it.
- ripr reuses results when a test loads a Ruby file that it wrote to a temporary directory. If results cannot be reused because a test changed or deleted a Ruby file of the project, a warning names the file.
- `--only` keeps `not_reached` when a test that does not reach the mutation fails. It reported an error before.
- When a signal stops ripr and its workers, the mutations that were running are `pending`. They were errors and lowered the score before.
- `ripr list mutants | head` and similar commands stop without an error. The exit code is 141.
- The GitHub Action works on a branch with a comma in its name. It stopped with a cache key error before.

## 0.8.1 — 2026-12-28

### Changed

- ripr also reuses results after an edit of a method together with an edit of a test. It tests again only the mutations that the edited method or the edited test file can change. It repeated all of them in this case before.

### Fixed

- Report an execution error instead of a detected mutation when the test also fails alone on the original code, for example because it needs another test or because a test left data in a shared database. The score can drop in a project with such tests. ripr warns about them by name.
- Count fewer mutations as detected by mistake when tests share a database, file, or port. ripr repeats such a detection a last time while no other tests run. The repeats could collide again before. Errors about database locks and duplicate values now also cause a repeat, except with `--rails`, where each worker has its own database.

## 0.8.0 — 2026-12-28

### Changed

- After an edit inside a method, ripr tests again only the mutations whose tests run that method. In Rack, 46–79% of the results stayed valid after an edit. `--call-graph-reuse` did this before, and is now the default without its slow tracing. Use `--no-call-graph-reuse` to turn it off.
- `.ripr/snapshot.json` is much smaller, because it has each list of tests only once. For seven files of Rack, it shrank from 36 MB to 6 MB. The first run after the update does not reuse older results.

### Fixed

- Count fewer mutations as detected by mistake. Tests that create a file with a fixed name can fail because two workers run them at the same time. ripr now repeats a mutation when its test fails with a system error such as `Errno::EEXIST`.
- Delete the temporary files that tests leave when ripr stops them. They stayed in the system's temporary directory, and could take gigabytes in an application that handles uploads.
- The GitHub Action reuses saved results when its inputs change. An input with a new value for each run, such as `since: ${{ github.event.before }}`, prevented all reuse before.

## 0.7.4 — 2026-12-27

### Changed

- After you edit a test, ripr repeats only the changed test files in the run without mutations, also when your code runs while the project loads or in background threads. It repeated all tests in this case before.
- `return_nil` skips methods whose return value no caller uses, such as a method that only enqueues a job. Tests cannot usefully detect these mutations. The score can change. `ripr list mutants --skipped` lists them with the reason `no caller uses the return value`.
- ripr finds unstable tests by running the tests that detect mutations again on the original code. An unstable test detects a mutation only if it fails three times in a row. One failure counted before, so an unstable test could hide a gap.

## 0.7.3 — 2026-12-27

### Changed

- After you add, edit, or remove a test, ripr tests again only the mutations that tests in the same file reach. It repeated every mutation before. The same applies to edits of `setup` and helper methods if the file only declares its own test classes or example groups. Edits of shared files, such as `test_helper.rb`, still repeat every mutation.
- When an unstable test fails in the parallel run without mutations, ripr repeats only a part of the tests and names the unstable test. It repeated all tests in one process before.

### Fixed

- ripr tests mutations in blocks that use `it` or numbered parameters such as `_1`. It excluded all of them before, with the warning `excluded ... unsupported instrumentation sites`. The score can change.
- `statement_removal` removes statements that contain a heredoc, such as `connection.execute <<~SQL`. ripr excluded them before.
- ripr no longer stops with `SyntaxError: ... unexpected void value expression` when a method ends with a `begin` block that contains `return` and `rescue`.

## 0.7.2 — 2026-12-27

### Added

- A run that receives SIGTERM, for example from a CI service or `timeout`, reports and saves the finished mutations, as with Ctrl-C. It exits with code 143. It lost these results before.
- A warning names the tests that start other processes when mutations are reported as not reached. ripr cannot observe the code that these processes run.

### Changed

- `--rails` runs the tests without mutations in parallel, with the number of workers of `--jobs` and a database for each worker. It used one process before.
- A mutation that survives its first tests shares the remaining tests among the workers of `--jobs`. One worker ran all of them before.
- ripr reuses results after a change of `--jobs`, or on a machine with another number of CPUs. A run with `--jobs 1` reuses only results of runs with `--jobs 1`.

## 0.7.1 — 2026-12-27

### Added

- `--rails` and `--boot` name the operation that prevents the reuse of results, with its file and line.
- `shard-plan` and `reach-map` name the operation outside the tests that ripr cannot track, with its file and line.

### Changed

- `shard-plan` accepts tests that read files outside the fixtures or start other processes. Each shard runs these tests again without mutations, and stops when their results differ from the plan. `shard-plan` stopped before.
- A shard that stops because tests differ from the plan names these tests.
- `--rails` and `--boot` spend less time on observing the start of the application.
- `reach-map` and `shard-plan` spend less time on recording the tests.

### Fixed

- `--rails` and `--boot` reuse results of applications that load `Forwardable` or the `debug` gem, or that evaluate ERB templates in their configuration. They repeated every mutation before.
- `--rails` reuses results whether or not the Bootsnap cache exists.
- `--rails` and `--boot` reuse results of applications that store the process ID at the start.
- `--reach-map` selects tests, and `shard-plan` works, when tests read or write files in threads.
- ripr reuses results, shard plans, and reach maps between the builds of CircleCI, GitLab CI, Buildkite, Travis CI, and Jenkins, and between containers. Variables that name the build, such as `CIRCLE_BUILD_NUM`, prevented this before.
- `--call-graph-reuse` tests a mutation again after an edit of a method that its tests run in a thread. It kept the old result before, which could be wrong.

## 0.7.0 — 2026-12-27

### Added

- `--rails` reuses results of applications that use PostgreSQL. ripr compares the contents of the test database, the server settings, and the extensions.
- `shard-plan` and `--reach-map` support Rails applications that use PostgreSQL.

### Fixed

- `shard-plan` works in Rails applications whose tests read assets through Propshaft.
- `--reach-map` selects tests in Rails applications that read the time zones at the start or read files with `Pathname` on Ruby 4.0. It ran the full baseline before.

## 0.6.3 — 2026-12-26

### Changed

- `--rails` and `--boot` start the application faster. ripr spends less time on the calls that it observes during the start.

### Fixed

- `--rails` reuses results when `CI` is set and a gem such as Action Mailbox or Devise loads its routes during the start.
- `--rails` and `--boot` reuse results when a gem defines the same methods in a different order in each run, as Capybara does.
- `--rails` reuses results when CI creates the SQLite test database again. Only the creation time of the database differs then.

## 0.6.2 — 2026-12-26

### Changed

- When ripr finds no tests, the error names the first file that it loaded and the option that selects other files.
- When a Minitest spec file uses `describe` before its helper is loaded, the error names the helper to load with `--boot`.

### Fixed

- A file that `--boot` loads can require files in `lib`, `test`, and `spec`, as test files can.
- `--boot` and `--rails` reuse cached results across CI runs. Variables such as `GITHUB_RUN_ID` have a new value in each run, and ripr used to test every mutation again. Reach maps ignore these variables too.
- `--boot` and `--rails` reuse cached results when the tests use `describe` from Minitest, or when the startup code calls `class_eval` with a block or reads `Thread.current`.
- `--boot` and `--rails` reuse cached results when the test helper starts SimpleCov.
- `--rails` reuses cached results in applications that use rspec-rails or load the helpers of a Rails engine.

## 0.6.1 — 2026-12-26

### Changed

- ripr mutates singleton methods that name their own class or module as the receiver, such as `def Codec.parse` in `module Codec`. It used to skip them.
- When a test requires a helper that is not on the load path, the error names the directory to add with `RUBYLIB`.
- The warning about tests that pass only in one process names the first tests that failed.
- RSpec suites take less time. A run of a few examples no longer visits every example group.

### Fixed

- Tests that run the code under test in a signal handler no longer fail with "can't be called from trap context".
- RSpec runs the examples that are most likely to detect a mutation first, also when they are in different groups. It used to run the groups in the order of the files.
- The GitHub action keeps the results of a run that fails a quality gate and of a second run on the same commit. The next run used to test every mutation again.

## 0.6.0 — 2026-12-26

### Added

- ripr warns when YJIT is enabled with `RUBYOPT` or `RUBY_YJIT_ENABLE`, which makes runs with short tests two to three times slower.
- ripr warns when tracked files changed during the run, for example fixtures that several tests write at the same time.

### Changed

- Most mutations that time out, such as those that wait forever, are no longer tested again in every run.
- A mutation that uses far more memory than its tests need is stopped and counts as a timeout, instead of exhausting the memory of the machine.
- When spec files fail to load, each cause is reported once instead of once for every file.
- Templates of Rails generators in `lib/generators` are excluded by default.
- A source file with a syntax error is reported with the line of the first error instead of every parser message.

### Fixed

- Tests and mutations that read standard input no longer wait for the terminal. They find it empty, as in CI.
- A mutation that makes a test exit with a failure counts as detected instead of as an error.
- Exit hooks of the tests, such as those of SimpleCov, no longer change the exit code of ripr or add text to its report.
- Tests that mock `nil.respond_to?` pass in ripr.
- Tests that count allocated objects fail less often in ripr, which allocated objects around literals and return values.
- A mutation in an endless loop is tested again after a change to a file that only the mutated code loads.

## 0.5.0 — 2026-12-26

### Added

- `--skip-failing-tests` continues without the tests that fail in the baseline and lists them.

### Changed

- The baseline can take 10 minutes instead of 1 before it times out, so slow suites no longer need `--timeout-base`, which also makes each mutation with an endless loop take longer.
- A failed baseline reports each failing test on its own line, at most 10 of them, and tells how to skip a test in ripr.
- Mutations in code that also runs while the project loads no longer run every test. They run the tests that reach them.
- Surviving mutations are diagnosed faster when many or slow tests cover them.
- The baseline is faster when tests evaluate the same comparisons and calculations many times.

### Fixed

- Cached results are reused in a new terminal or agent session, after a `cd`, and in later runs of the GitHub action. Environment variables such as `OLDPWD` and `GITHUB_RUN_ID` used to discard them.

## 0.4.0 — 2026-12-25

### Added

- `--kill-matrix` compares tests by the mutations they kill.
- `ripr select-tests` prints the test files that a change can affect.
- `critical` in the configuration and `--critical` require every mutation in chosen files to be detected.
- `--watch` runs again after each change.
- `--time-budget` stops mutation tests after a set time. A later run finishes the pending mutations.
- `--mutants-per-line` limits the mutations tested on each line of a large diff.
- `--operators full` includes `call_removal`.
- The GitHub Action passes additional arguments with `args`.
- Reports name the test that used to detect a surviving mutation when the method has not changed.

### Changed

- Runs are faster and use less memory, most of all on large suites, on large source files, and in code without the `frozen_string_literal` comment.
- The baseline is split across workers outside Rails. If tests share files or ports, use `--jobs 1`.
- Tests that loop endlessly stop before the timeout. Other timeouts are repeated once with a longer limit, so a busy machine no longer counts as a detected mutation.
- `--verify-killed` is faster because it replays only the tests that ran for each mutation.
- `--reach-map` and `--call-graph-reuse` keep working after more kinds of edits, such as adding a line to a method.
- Ctrl-C keeps the finished results.
- Minitest files named `test_*.rb` or `spec_*.rb` and Minitest specs in `spec/` are found without configuration.
- A run fails when no source file matches, instead of reporting a score of 100. ripr also warns about each path that matches nothing.
- ripr warns about acceptances that match no mutation, and before a run in which `--full` overrides `--since`.
- Errors name a missing test framework dependency, say that test-unit is not supported, and name the option that allows a longer baseline.

### Fixed

- `--verify-killed` no longer turns correct kills into errors because of a busy machine, tests that share files, or tests that did not run for the mutation.
- `ripr list mutants` applies `--since` and `--only`.
- Projects whose gemspec loads the library can run.
- Tests no longer run again at exit when the `boot` file requires `minitest/autorun` or `rspec/autorun`.
- Class-level hooks of minitest-hooks, such as `before_all` and `around_all`, run.
- A mutation counts as detected when the exception that fails the test cannot produce its message.
- Tests that read `ARGV` no longer see the options of ripr.
- ripr shows the error when RSpec cannot load any spec file.
- A signal while ripr reads the result of a worker no longer ends the run.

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
