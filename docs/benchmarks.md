---
title: Benchmarks
---

# Benchmark corpus

The timing benchmark covers one file per project with comparison mutations and one ripr worker. The Rails case boots Fizzy with its SQLite test databases and runs three upstream model test files.

| Project | Pinned revision | Mutated file | Tests |
| --- | --- | --- | --- |
| diff-lcs | [aca4bd7](https://github.com/halostatue/diff-lcs/tree/aca4bd72c80231e0646071ad533c65820a4ecc93) | `lib/diff/lcs/change.rb` | `spec/**/*_spec.rb` |
| tzinfo | [d5893c9](https://github.com/tzinfo/tzinfo/tree/d5893c99bbcd842af86023f02a84fac1659b3031) | `lib/tzinfo/timestamp.rb` | `test/tc_timestamp{,_with_offset}.rb` |
| hashdiff | [d6ac7e7](https://github.com/liufengyun/hashdiff/tree/d6ac7e74ee5b362e067e27312ec7545c7845ce45) | `lib/hashdiff/util.rb` | `spec/**/*_spec.rb` |
| Fizzy | [0ecbcce](https://github.com/basecamp/fizzy/tree/0ecbccecdd76fe8f1850da4c5233998dfd148ea6) | `app/models/assignment.rb` | `test/models/{assignment,card,comment}_test.rb` |

Each cold run clears ripr's cache and measures the complete file. The edited run appends a comment to one comparison line and measures `--since HEAD` with the cache from the preceding cold run. Five alternating pairs include CLI startup, planning, application boot, test execution, and reporting. Dependency installation and database setup happen before timing. The gem-only `disabled_overhead` metric is the ratio of inactive-instrumentation to plain test time, minus one, using five runs per mode.

## Local baseline

Ruby 4.0.10 on a shared Apple M4 Pro workstation running macOS 26.3. Times are medians with the observed range in seconds. The measured ripr revision was [`ee470d9`](https://github.com/ydah/ripr/commit/ee470d9730715323718042dd1258cb7e65060357).

| Project | Cold | Edited | Cold baseline tests | Cold / edited mutants |
| --- | ---: | ---: | ---: | ---: |
| diff-lcs | 11.473 (11.030–11.871) | 10.882 (10.789–12.591) | 322 | 16 / 1 |
| tzinfo | 0.922 (0.753–1.075) | 0.930 (0.811–1.071) | 177 | 28 / 2 |
| hashdiff | 0.816 (0.773–0.983) | 0.752 (0.721–0.769) | 119 | 7 / 1 |
| Fizzy | 8.605 (6.343–10.569) | 9.097 (5.747–9.913) | 27 | 1 / 1 |

The disabled-instrumentation samples overlapped with their plain samples on this host. The table gives medians and observed ranges in milliseconds.

| Project | Plain | Inactive instrumentation | Disabled overhead |
| --- | ---: | ---: | ---: |
| diff-lcs | 9975.55 (7634.46–10525.58) | 10452.93 (9721.64–11185.37) | +4.8% |
| tzinfo | 15.91 (11.77–22.87) | 13.61 (11.44–19.91) | −14.5% |
| hashdiff | 37.35 (26.83–42.30) | 32.46 (24.47–39.79) | −13.1% |

### Fork warmup

On the same host and Ruby version, five alternating pairs on Fizzy ran 27 baseline tests and executed 15 mutants per run with four workers. Median wall time was 16.47 seconds without warmup (15.29–17.63) and 15.92 seconds with warmup (14.24–18.23). The ranges overlap and all mutation verdicts matched. The ripr code included the [SQLite snapshot fix](https://github.com/ydah/ripr/commit/67e8018).

Use the Fizzy setup above with `--rails --full --profile --jobs 4 --timeout-base 10000 --operators comparison,condition_negation,return_nil`. Target `app/models/assignment.rb` and `app/models/card/{assignable,taggable,closeable}.rb`. For the control, preload a Ruby file defining `def Process.warmup; end` via `RUBYOPT=-r/path/to/file.rb`.

### Rails pull request with a recorded reach map

Six rounds on macOS 26.3 (arm64), with Ruby 3.4.7 and 12 workers, measured the SQLite suite at the merge commit of Fizzy's time window parser refactor. Each round used a different order for the three commands. The timings cover the whole command after database setup and reach-map recording. [Fizzy PR #2135](https://github.com/basecamp/fizzy/pull/2135)

| Command | Tests run | Median wall time (observed range), seconds |
| --- | ---: | ---: |
| `bin/rails test` | 831 | 6.98 (6.30 to 8.96) |
| `ripr --since … --reach-map …` at `f4927fa` | 100 | 9.19 (8.46 to 9.83) |
| `ripr --since … --reach-map …` at `3bdecb3` | 84 | 7.07 (6.62 to 7.89) |

Tracking gem templates cut the median diff run by 23%. The updated diff run finished ahead of the ordinary test command in three of six rounds, with a median 0.09 seconds longer. Every diff run produced the same report as a full ripr baseline of 831 tests. All 13 variants were killed, with zero errors or timeouts. [Previous ripr revision](https://github.com/ydah/ripr/commit/f4927fa31d5c883d0995f9e210ac84cfff1f8abe) · [Updated ripr revision](https://github.com/ydah/ripr/commit/3bdecb377f282a7f657077a098240ecb1a759e48)

With library file-read checks and Rails template fingerprints, the same replay ran 100 of 831 baseline tests. Its mutation report matched the report from the full baseline byte-for-byte. [Measured ripr revision](https://github.com/ydah/ripr/commit/f93f90c9c83535d34c90ac2b410dc34c5c24bcc3)

In six more rounds on the same workload, skipping result-cache dependency tracking in selected runs lowered median wall time from 6.98 seconds (6.34–7.66) to 6.72 seconds (6.31–7.53). The ordinary test suite took 6.96 seconds at the median (6.16–8.30). The updated diff run finished ahead of the ordinary suite in three of six rounds. Both diff revisions ran 84 baseline tests, and all twelve diff reports matched the full baseline report byte for byte. [Previous ripr revision](https://github.com/ydah/ripr/commit/2d10e5232e3f41db1ac50b361fb3471d0c5db33e) · [Updated ripr revision](https://github.com/ydah/ripr/commit/8c69b7b8ac1c1cc6e9d386f70e2a42beaeaab37b)

To reproduce, check out the base below in a clean Fizzy clone before installing dependencies. Use the locked Fizzy bundle for Rails. Copy its Gemfile and lockfile outside the clone and add `gem "ripr", path: "/path/to/ripr", require: false` for ripr. Install that bundle and set `BUNDLE_GEMFILE` to its absolute Gemfile path. Use the same environment to record and replay the map.

```bash
base=95c82a234b1e927e590c3934b9513dde76e63ed8
head=01a5d194ba3fe7a20f8bf4da0358fd493aa4d481
target=app/models/time_window_parser.rb
map=$(mktemp)
app_gemfile="$PWD/Gemfile"
flags=(--rails --framework minitest --jobs 12 --timeout-base 240000
  --tests 'test/*_test.rb'
  --tests 'test/{channels,controllers,helpers,jobs,lib,mailers,models}/**/*_test.rb')
export RAILS_ENV=test DATABASE_ADAPTER=sqlite LC_ALL=C CI_PROGRESS_BAR=0

git switch --detach "$base"
BUNDLE_GEMFILE="$app_gemfile" bin/rails db:prepare
```

Save the two `storage/test*.sqlite3` files from this setup. Before recording and before each timed command, remove the existing test database files and sidecars in `storage/test*.sqlite3*`, restore the two copies, and empty `tmp/storage/files`. Move `.ripr/` out of the clone between runs so each command starts without a result cache.

```bash
bundle exec ripr reach-map "${flags[@]}" "$target"
cp .ripr/reach-map.json "$map"
git switch --detach "$head"
```

Keep Rails parallelism at its upstream default. Record a separate map with each ripr revision. Run the ordinary Rails command once and the diff command once for each revision in each round. Use each of the six possible command orders once. Check the baseline test count and fallback warnings before comparing times.

```bash
BUNDLE_GEMFILE="$app_gemfile" bin/rails test
bundle exec ripr "${flags[@]}" --since "$base" --reach-map "$map" \
  --profile --reporter agent-v2 --reporter json "$target"
```

For the full ripr control, omit `--reach-map "$map"`.

With 64 untracked shard artifacts in `.ripr/`, six rounds on the same Fizzy change measured median wall times of 5.11 seconds (4.91–5.40) for Rails, 6.01 seconds (5.64–6.40) for the previous diff run, and 4.96 seconds (4.84–5.55) for the updated diff run. The updated diff finished within the Rails test time in four of six rounds. Both diff revisions ran 65 tests and produced byte-identical reports to the 831-test control, with all 13 variants killed. [Previous revision](https://github.com/ydah/ripr/commit/4123574ecd084123eb9cf46191f61fb19ceaef07) · [Updated revision](https://github.com/ydah/ripr/commit/603c8a00fb3691ffd9eba7fdc7b273a91cf205c6)

Without a prior `.ripr/` directory, twelve alternating pairs on the updated revision measured median wall times of 4.78 seconds (4.58–5.91) for Rails and 4.93 seconds (4.83–5.46) for the diff run. The diff finished within the Rails test time in two of twelve pairs. All 24 timed commands passed. All twelve diff reports matched the 831-test control byte for byte. The first attempt at the full control failed a Fizzy ID assertion and passed on retry.

In a six-round comparison on the same revision, the median was 4.94 seconds (4.92–5.25) with `bundle exec ripr`, 4.97 seconds (4.94–5.04) with `bundle exec ruby /path/to/ripr/exe/ripr`, and 4.88 seconds (4.82–5.29) for Rails. Both diff commands ran 65 tests and matched the full control.

Use the setup above with Ruby 3.4.7 and 12 workers. Use the same command form to record and replay each map. Bundler loads a different set of Ruby files when the invocation changes, which can trigger a full baseline. For the clean runs, start each command without `.ripr/` and alternate the command order across twelve pairs. For the artifact runs, create four untracked report files in each of 16 subdirectories under `.ripr/previous-shards/` before each timed command. Use the same recorded map for both revisions in the artifact runs and run each possible order of the Rails command and the two diff commands once.

### Cross-tool verdicts

With ripr at `e065271` and [Mutineer 1.8.2](https://github.com/davidteren/mutineer/tree/354c77deb972b2d6e663b5218e0a20b41217f69a), both tools killed all 52 comparison variants with identical source edits across the four pinned workloads. The handwritten oracle added eight executed pairs with matching verdicts, including six survivors, and one edit reached by neither tool.

Unpack the Mutineer 1.8.2 gem and pass its directory to `bundle exec ruby script/compare_verdicts.rb` to check the oracle. To check a corpus workload, add `--operators comparison` and pass the prepared project directory, mutated file, framework, and test globs after the Mutineer directory. Use `--rails` for Fizzy and `--mutineer-boot lib/diff-lcs.rb --mutineer-strategy redefine` for diff-lcs, whose whole-file reload would re-execute `undef :position`.

### Core diagnosis

At [`f17f988`](https://github.com/ydah/ripr/commit/f17f988) on Ruby 4.0.9, `bundle exec ruby script/self_mutate.rb` measured a 90.5% Core score. Of the 61 gaps whose v1 report kind was `not_detected`, three had unchanged observed exits and 13 had changes missed by tests. The remaining 45 lacked comparable, repeatable exit observations. The `core-mutations` CI artifact includes the per-mutation stages and examples.

### PostgreSQL worker setup

Seven paired runs on PostgreSQL 14 compared creating an empty worker database and restoring a dump against cloning the same snapshot as a template. Median worker setup fell from 77 to 62 ms for a 9.9 MB database with 2,000 rows and from 167 to 70 ms for a 22.2 MB database with 60,000 rows. Both produced the same data and schema checksums. Preparing the template adds one copy per ripr run.

### Compiler equivalence

On CRuby 3.3.12 and 4.0.9, all 695 valid dynamic variants from the four pinned files compiled with the full operator profile. No two variants shared the same normalized bytecode, and none matched the original. Both compilers detected a dead-branch control. The comparison retains instructions, operands, and line information and drops compiler node IDs and source columns.

Run `bundle exec ruby script/measure_tce.rb FILE ...` on the four files above to reproduce the counts. This measurement covers bytecode identity. Ripr uses test observations to report whether a mutation changes a method's behavior.

### Diagnostic guidance

On Ruby 4.0.10, the mean guidance rate across the four pinned projects was **71.43%**. The run used the default mutation operators and two ripr workers. A surviving mutation counts toward the rate when the v2 report identifies where it stopped and provides concrete operands, comparison values, a branch pattern, or an observed difference at the method exit. Each project's rate uses all of its survivors as the denominator. [Measured revision `9287b08`](https://github.com/ydah/ripr/commit/9287b0822d69701bbdc6f8d0f99b215e05fa8ca7)

| Project | Survivors with guidance | All survivors |
| --- | ---: | ---: |
| diff-lcs | 31 | 39 |
| tzinfo | 9 | 16 |
| hashdiff | 5 | 10 |
| Fizzy | 1 | 1 |

## Reproduce

Use Ruby 4.0.10, Bundler, Git, curl, tar, and the Fizzy system libraries listed in the [benchmark workflow](https://github.com/ydah/ripr/blob/main/.github/workflows/benchmark.yml). The runner downloads the archived revisions into temporary directories, installs dependencies, and writes wall-time samples, mutation counts, and ripr profiles to JSON.

```sh
ruby script/benchmark_corpus.rb run /tmp/ripr-benchmarks.json
ruby script/benchmark_corpus.rb trend /tmp/ripr-benchmarks.json
ruby script/benchmark_corpus.rb diagnostics /tmp/ripr-diagnostics.json
```

The diagnostics report includes the project revisions, baseline test counts, and individual v2 gaps used to compute the rate.

On macOS with Homebrew OpenSSL 4 as the default, set `BUNDLE_BUILD__OPENSSL=--with-openssl-dir=$(brew --prefix openssl@3)` for Fizzy's locked OpenSSL gem.

Every push to `main` runs the corpus on Ubuntu 24.04. The [Benchmarks workflow](https://github.com/ydah/ripr/actions/workflows/benchmark.yml) shows the trend across recent successful runs and publishes the underlying samples in its `ripr-benchmarks` artifact.
