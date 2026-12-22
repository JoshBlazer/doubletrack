# Design note: MySQL apps

Status: **proposed**. Related: ADR 0041 (MySQL snapshots are compared and repaired table by
table), ADR 0037 (PostgreSQL), ADR 0004 (snapshot isolation, never transactions), ADR 0018
(canonical SQL), RISKS R7, R18.

## Goal

Replay apps on MySQL 8.0+ through either Rails adapter (`mysql2`, `trilogy`), with the same
guarantees as on SQLite and PostgreSQL.

**Exit check:** shop on MySQL (`SHOP_DATABASE_URL=mysql2://…` and `trilogy://…`) in CI against
a MySQL service: the M10 checks (private databases, A/A′ identical, the same finding id as on
SQLite, a repro that passes on 8.0 and fails on 8.1 run for real, no databases left), plus
snapshot specs against the real server.

## Connection settings

As with PostgreSQL, the twin reads the app's **test** configuration (or the `DATABASE_URL`
Doubletrack was started with) and points itself at `dt_<hash>_<role>`.

PostgreSQL passes the connection on as a URL. That loses settings on MySQL: `variables:`
(often `sql_mode`) is a Hash and can't be written in a URL, and `socket`, `encoding`,
`strict` and `ssl_*` matter too. So the twin deletes its own `DATABASE_URL` and answers
`config.database_configuration` with the whole test configuration under the `doubletrack`
environment, changing only `database`.

## Snapshots (ADR 0041)

MySQL has no `CREATE DATABASE … TEMPLATE`. Copying every table costs about 25 ms per table
(300 tables: 3–8 s per session, MySQL 8.4 in Docker). Most sessions change a few tables, so a
restore finds those and copies only them:

```
build(template_path)   control A, once per snapshot kind: as PostgreSQL

restore(template_path) every twin, before every session
  end other connections to own (KILL; as WITH (FORCE) does, R18)
  for template and own: SHOW CREATE TABLE for every table, views, triggers
  views or triggers differ, or own is missing → drop and recreate own; every table is "changed"
  changed = definition differs (it includes AUTO_INCREMENT) or CHECKSUM TABLE differs
  drop own's extra and changed tables
  recreate the changed tables, INSERT … SELECT their rows, recreate their triggers
```

With 300 tables a restore takes 0.22 s when nothing changed and 0.28 s when 5 tables did, on
the same server. The first restore finds an empty database, so it copies everything. The template's
definitions and checksums are read once per twin.

* `AUTO_INCREMENT` counters move even when an insert is rolled back. They're part of
  `SHOW CREATE TABLE`, so such a table counts as changed.
* Rows are copied with `foreign_key_checks=0`, `sql_mode=NO_AUTO_VALUE_ON_ZERO` and
  `time_zone=+00:00`, as `mysqldump` does, and generated columns are left out.
* Views and triggers are copied. Stored routines and events aren't: a template that has any
  is refused with a clear message.
* `lock_wait_timeout` is 60 s on the maintenance connection, so a stuck lock is an error and
  not a hang (MySQL's default is a year).

The maintenance connection uses the app's own client gem (`mysql2` or `trilogy`) directly,
not Active Record, for the same reasons as `PostgresAdmin`.

## SQL normalization

Two things differ from SQLite and PostgreSQL, so the recorder marks MySQL writes with
`"dialect": "mysql"` in the raw trace. Normalization uses the mark and drops it.

* **String syntax.** `'it\'s'` is one string in MySQL and `"x"` is a string, not an
  identifier. Reading them the standard way splits literals in the wrong place.
* **Values without names.** Rails sends MySQL writes with the values inlined (`trilogy`
  always, `mysql2` by default), so there are no binds. Then `ignored_columns` would silently
  do nothing and findings would say `sql_literals[3]`. When every literal's column is plain
  from the text (single-row `INSERT`, `col = value`), normalization moves it to `binds` under
  the column's name, as on the other databases. Other literals stay in `sql_literals`.

## Reproductions

The recipe file, as on PostgreSQL: `snapshots/<hash>.mysql.json`.

## Limitations

* MySQL 8.0+. MySQL 5.7 is refused.
* The user needs all privileges on databases named `dt_%`.
* A changed row is missed if `CHECKSUM TABLE` (32 bits) collides, with the definition and
  counter unchanged too: about 1 in 4 billion per changed table.
* `ignored_columns` doesn't reach multi-row inserts (`insert_all`), as on the other databases.
* MariaDB is refused: it wasn't tested.
* `sql_mode` `ANSI_QUOTES` and `NO_BACKSLASH_ESCAPES` aren't considered when reading SQL text.
* Database-side time (`NOW()`) isn't frozen, as on the other databases.
