---
title: Rails
---

# Rails

Run ripr from the application root with `--rails`.

```sh
bundle exec ripr --rails --since origin/main
```

With no custom `include` setting, ripr selects Ruby files under `app/` and `lib/`. It sets the test environment, boots the application with instrumentation active, and gives each worker a clean copy of the test database. It runs with Spring disabled so the process loads the instrumented code. Keep any Bootsnap setup in `config/boot.rb`.

## Custom boot files

Use `--boot FILE` for a different environment file. ripr also recognizes a conventional Rails application when you pass `--boot` alone. In other Ruby projects, `--boot` runs custom setup before loading tests.

## Test databases

Start with the test database prepared.

- **SQLite** uses file copies.
- **PostgreSQL and MySQL** require their dump and restore clients on `PATH` and test credentials that can create and drop isolated databases on the test server. Name server-backed test databases with a `test` component, such as `myapp_test`.

### PostgreSQL template cache

Set `RIPR_POSTGRESQL_TEMPLATE_CACHE=1` to reuse an eligible PostgreSQL worker template when the booted database matches. Use a direct or session-pooled PostgreSQL connection and a `pg_restore` client with `--restrict-key`. Databases with unlogged tables, populated materialized views, or extensions beyond `plpgsql` use a per-run copy.

PostgreSQL keeps a sealed `ripr_test_cache_*` database for each test database, project, and role. Drop the retained templates to reclaim disk space or before running `pg_upgrade`.

## Caching

`--boot` and `--rails` reuse cached results when observed startup inputs match. Rails can reuse results with SQLite, with PostgreSQL, or with no database. ripr compares the contents of the test database, but not the time when Rails created it. For PostgreSQL, it also compares the server settings and the versions of the extensions. External boot scripts, untracked startup operations, connections that do not use Active Record, and MySQL require a fresh run. In that case, ripr names the operation, with its file and line if your project calls it.

`--baseline-runs` and sharding use one worker in Rails to keep the test database and worker identity consistent.
