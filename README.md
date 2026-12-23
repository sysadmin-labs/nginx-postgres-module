# nginx-postgres-module

[![Build & Test][build-test-badge]][build-test-link]
[![FreeBSD][freebsd-badge]][freebsd-link]
[![Pool][pool-badge]][pool-link]
[![A/UBSan][sanitizers-badge]][sanitizers-link]
[![Valgrind][valgrind-badge]][valgrind-link]
[![Reload][reload-badge]][reload-link]
[![CodeQL][codeql-badge]][codeql-link]
[![Lint][lint-badge]][lint-link]

[build-test-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/build-test.yml/badge.svg
[build-test-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/build-test.yml
[freebsd-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/freebsd.yml/badge.svg
[freebsd-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/freebsd.yml
[pool-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/pool.yml/badge.svg
[pool-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/pool.yml
[sanitizers-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/sanitizers.yml/badge.svg
[sanitizers-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/sanitizers.yml
[valgrind-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/valgrind.yml/badge.svg
[valgrind-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/valgrind.yml
[reload-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/reload.yml/badge.svg
[reload-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/reload.yml
[codeql-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/codeql.yml/badge.svg
[codeql-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/codeql.yml
[lint-badge]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/lint.yml/badge.svg
[lint-link]: https://github.com/sysadmin-labs/nginx-postgres-module/actions/workflows/lint.yml

Talk to PostgreSQL from nginx, without anything in between.  A location
holds a query, the answer comes back as text or JSON, and what the database
did -- rows or no rows, a change or no change -- becomes the status code.

The module does not wait on the database.  Connecting, preparing a
statement, sending a query and reading its result all go through libpq's
asynchronous calls inside nginx's event loop, so a worker with a slow query
in flight, or a slow first prepare, goes on serving everything else.
Connections are kept in a pool per worker rather than opened per request.

## Directives

### postgres\_server

**syntax:** `postgres_server <ip>[:<port>] | unix:<dir> [port=<port>] [dbname=<name>] [user=<user>] [password=<pass>]`

**context:** upstream

```nginx
upstream database {
    postgres_server 127.0.0.1:5432 dbname=shop user=www password=secret;
}
```

Several `postgres_server` lines in one `upstream` block are used in turn.

### postgres\_keepalive

**syntax:** `postgres_keepalive off | max=<count> [mode=single|multi] [overflow=ignore|reject]`

**default:** `max=10 mode=single overflow=ignore`

**context:** upstream

How many connections a worker keeps open, and what happens when they are
all busy: `ignore` lets the request have a connection of its own and closes
it afterwards, `reject` answers `503`.

`mode=multi` hands a pooled connection only to a request for the
`postgres_server` line it was opened for, so it is logged in to that line's
database as that line's user.  `mode=single` hands out whichever
connection is in the pool, whatever line it was opened for, which is only
safe while the lines all log in alike.  So an upstream with `mode=single`,
or with no `postgres_keepalive` at all, whose lines differ in `dbname=`,
`user=` or `password=` works as `mode=multi` does, and nginx says so with
a `notice` when it starts.

A pooled connection whose server has gone away is noticed only when the
next request is sent on it, and that request answers `500`; the module
does not try again on a fresh connection.  The connection is closed, and
the request after it gets a new one.

### postgres\_pass

**syntax:** `postgres_pass <upstream>`

**context:** location, if in location

### postgres\_query

**syntax:** `postgres_query [<methods>] <query>`

**context:** http, server, location, if in location

The query to send.  It may contain variables, and a location may hold one
query per method:

```nginx
location = /cats {
    postgres_pass database;
    postgres_query HEAD GET "select name from cats";
    postgres_query POST     "insert into cats (name) values ($name)";
    postgres_output json;
}
```

A request whose method has no query, and where a method list was given,
gets a `405`.

#### Prepared statements

A query that starts with a colon is sent as a prepared statement.  The
colon is not part of the query, and inside it `:name` stands for the nginx
variable `$name`, which goes to the server as a parameter and is never
written into the query text:

```nginx
location = /cat {
    postgres_pass database;
    postgres_query ":select name from cats where id = :i:arg_id";
    postgres_output value;
}
```

- `:name` is a parameter of type `text`.  A name is letters, digits and
  `_`, so `:arg_id` is `$arg_id` and `:cookie_session` is
  `$cookie_session`.
- `:x:name` gives it a type: `t` or `s` for `text`; `i`, `d` or `n` for
  `integer`; `f` for `double precision`; `b` for `boolean`; `j` for
  `json`.  Any other letter leaves the type to the server.  It also means a
  one-letter name is never followed by a colon: `:a:` is read as a type.
- `::` is a cast and stays what it is, as in `:i:arg_id::text`.
- The same name twice is one parameter.
- A variable that does not exist, such as an argument the request did not
  send, is NULL.  An argument sent empty is an empty string, which an
  `integer` parameter refuses with a `500`.
- The value goes to the server as nginx has it.  `$arg_` variables are not
  URL-decoded, so `?name=a%20b` binds `a%20b`.
- No more than 30 different names in one query.  A query in the
  configuration with more is refused when nginx starts; one that gets more
  through `$sql` or a partial answers `500`.

A connection prepares a statement the first time it sees the query and
uses it from then on, for as long as the connection lives in the pool.  It
remembers up to 256 of them; a query beyond that goes out with its
parameters, unprepared.  A prepare that fails is not remembered, and that
request sends its query with its parameters instead.

A prepared statement keeps the result columns it was planned with, and the
server refuses to run one whose `select *` would now give others, after
the table gained or lost a column: `cached plan must not change result
type`.  The module then sets that statement aside and prepares the query
again within the same request, once, so the answer has the new columns;
the old statement stays on the connection, unused, and its slot counts
toward the 256.  A statement that names its columns is planned anew by the
server itself, even when the table was dropped and created again under it.

Two more forms build the query out of variables.  A query of nothing but a
colon and a lowercase word, `:list`, takes its text from `$sql` and puts the
word into `$action`.  `:@:key` puts in the value under `key` of a JSON
object in `$meta`, written `{"key":"..."}` with no space after the colon; a
partial may hold partials of its own, up to eight deep.  A missing `$sql`,
`$meta` or key answers `500`, and the error log says which one it was.

```nginx
location = /cats {
    set $meta '{"cond":"id = :i:arg_id"}';
    postgres_pass database;
    postgres_query ":select name from cats where :@:cond";
    postgres_output value;
}
```

What these forms bring in is SQL, not a value.  A partial is read like the
rest of the query, so a `:name` in it is a bound parameter, but a `$name` in
it is replaced by that variable's value as it stands, unescaped, and
becomes part of the query text; whatever `$sql` holds is query text
altogether.  So both have to come from a source trusted as much as the
configuration itself, never from the request.  A value from the request
belongs in a `:name` parameter, whether in the query or in a partial.

### postgres\_output

**syntax:** `postgres_output rds | text | value | binary_value | json | hex | none`

**default:** `rds`

**context:** http, server, location, if in location

- `text` -- every value, row by row, separated by newlines, with `(null)`
  for a NULL and no trailing newline
- `value` -- one row with one column and nothing else, or a `500`
- `binary_value` -- the same, unconverted
- `json` -- an array of objects; NULL is `null`, integers are numbers, a
  single `json` or `jsonb` column is passed through as it stands
- `hex` -- the value in hexadecimal, for a `bytea`
- `rds` -- the row-data-stream format `ngx_rds_json` and `ngx_rds_csv` read
- `none` -- nothing, for a location that only sets variables or a status

### postgres\_rewrite

**syntax:** `postgres_rewrite [<methods>] <condition> [=]<status>`

**context:** http, server, location, if in location

Turn what the database did into a status code.  An `=` in front of the
status keeps the response body; without it the body is dropped, which is
what a `204` or a `304` requires.

The conditions are `no_changes` and `changes` -- whether a statement
touched any row -- `no_rows` and `rows`, and `no_errors` and `errors`.

The last pair is not about the query failing: a query the database refuses
never reaches a rewrite and answers `500`.  They look for a column whose
name starts with `error` and has a value in the first row, which is for a
stored procedure that reports its own trouble in the result set rather than
by raising.

```nginx
location = /cats {
    postgres_pass database;
    postgres_query GET "select name from cats where id = $id";
    postgres_rewrite no_rows 404;
    postgres_output json;
}
```

### postgres\_set

**syntax:** `postgres_set $<variable> <row> <column> [optional|required]`

**context:** http, server, location

Put one field of the result into a variable.  The row is a number, the
column a number or a name.  `required` answers `500` when the field is
missing or NULL; `optional`, the default, leaves the variable empty.

### postgres\_escape

**syntax:** `postgres_escape $<escaped> [[=]$<unescaped>]`

**context:** http, server, location

Quote a value for use in a query: the result is the value with any quote
in it doubled, wrapped in single quotes, ready to be put straight into
`postgres_query`.

A value that is not there, or is empty, becomes `NULL` -- so a missing
argument gives `where name = NULL`, which matches nothing, rather than a
query that will not parse.  An `=` in front of the source variable changes
that one case: an empty value then becomes `''` instead of `NULL`.

```nginx
location = /cats {
    postgres_pass database;
    postgres_escape $name $arg_name;
    postgres_query "select id from cats where name = $name";
    postgres_output value;
}
```

### postgres\_connect\_timeout

**default:** `10s`

**context:** http, server, location

### postgres\_result\_timeout

**default:** `30s`

**context:** http, server, location

How long to wait for the result of a query.  When a statement is prepared
first, the prepare is part of that wait: one timeout for the request, not a
fresh one for each round trip.  A query that takes longer ends the request
with a `504`; it does not end the query, which goes on running in the
database.

## Variables

`$postgres_columns`, `$postgres_rows`, `$postgres_affected` and
`$postgres_query` -- the shape of the result, how many rows a statement
changed, and the query that was sent.

## Building

Needs libpq and its headers: `libpq-dev` on Debian and its relatives, the
`postgresqlNN-client` port on FreeBSD.

```sh
./configure --add-module=/path/to/nginx-postgres-module
```

or as a loadable module:

```sh
./configure --with-compat --add-dynamic-module=/path/to/nginx-postgres-module
```

```nginx
load_module modules/ngx_postgres_module.so;
```

`config` asks `pg_config` where libpq is, which is the answer on any system
with a PostgreSQL client installed.  Where that is not on the path:

```sh
PG_CONFIG=/opt/pgsql/bin/pg_config ./configure --add-module=...
LIBPQ_INC=/opt/pgsql/include LIBPQ_LIB=/opt/pgsql/lib ./configure --add-module=...
```

## Testing

```sh
ci/build.sh 1.30.5 /tmp/nginx-postgres
ci/postgres.sh
TEST_NGINX_BINARY=/tmp/nginx-postgres/sbin/nginx prove -r t/
ci/pool.sh /tmp/nginx-postgres/sbin/nginx
ci/prepare.sh /tmp/nginx-postgres/sbin/nginx
ci/reuse.sh /tmp/nginx-postgres/sbin/nginx
```

`ci/build.sh freenginx-1.30.4 /tmp/freenginx-postgres` builds freenginx
instead, from freenginx.org.

`ci/postgres.sh` starts a cluster of its own in `ci-work/`, with the rows
the suite expects, and throws it away with that directory.  It does not
touch a system cluster, and it leaves an already running server on its port
alone.

`ci/pool.sh` is the one the suite cannot replace.  Test::Nginx sends a
request and waits for the answer, so the keepalive pool is never under
pressure in `t/`: a module that opened a connection per request and never
gave one back would pass every block there.  That script sends forty
requests at once through a pool of two and then asks `pg_stat_activity` how
many connections are left.

`ci/prepare.sh` is the other one.  A worker that stopped for the length of a
query would answer every block in `t/` all the same, only later.  The script
runs one worker, holds a lock on a table of its own so that the database
parks a query there, and asks a location that has nothing to do with the
database while that query waits: as a plain query, as a statement prepared
for the first time, and with the timeout running out, the client going away
or the server ending the connection in the middle of that prepare.

`ci/reuse.sh` runs the pool over the server's Unix socket, in both modes.
It checks that the second request runs on the backend of the first and
that a prepared query finds its statement again; then it ends the server's
session behind a connection in the pool and sends the next request onto
it.  It stops the worker meanwhile, so that
the pool takes in the server's last message without noticing that the
connection is gone, and it talks to the server over its Unix socket, where
the query then cannot even be sent.  That request may fail; the worker has
to survive it, and the one after it has to be answered on a new
connection.  Whether that send fails at once is up to libpq, so the script
does the same once more against `ci/fakepg.py`, a few lines of Python that
speak just enough of the protocol: it ends the session with the same
message but keeps its socket open for writing, and the query goes out with
every libpq.  That request has to fail at once, not wait out
`postgres_result_timeout`.

## License

BSD 2-Clause, see [LICENSE](LICENSE).
