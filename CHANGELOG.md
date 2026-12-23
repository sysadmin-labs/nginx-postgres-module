# Changelog

Newest first.  Dates are release dates.

## 1.0.2 (2026-12-23)

### Fixed

- **The module did not build against freenginx.**  1.0.0 and 1.0.1
  stopped at `unknown type name
  'ngx_http_script_complex_value_end_code_t'`.  The code that ends a
  complex value exists from nginx 1.30.4 and 1.31.3, and the module took
  it by the version number; freenginx 1.30.4 reports that number and has
  no such code.  It is left out there now, as for an nginx before 1.30.4.
  Nothing changes for nginx.

### Changed

- CI: Build & Test builds the module against freenginx 1.30.4 and runs
  the suite, `ci/prepare.sh` and `ci/reuse.sh` there.  `ci/build.sh`
  takes `freenginx-<version>` for that and fetches from freenginx.org;
  the release is pinned in `.github/versions.env` like the nginx ones.

## 1.0.1 (2026-12-22)

### Fixed

- **A request on a pooled connection whose server had gone away waited
  out `postgres_result_timeout` and answered 504.**  The server's last
  message and the end of the stream reach the socket together, the pool's
  idle handler reads the message, and libpq looks for the end only at the
  next read.  The libpq of the GitHub runners takes the write of the next
  query on that socket for a success and keeps the error for that read;
  the module then waited for the socket to become readable, and it had
  been since before the query.  epoll does not report that twice.
  `ci/reuse.sh` failed so on Ubuntu in both keepalive modes, with "upstream
  timed out while waiting for result".  The module now looks at the
  connection once more right after a query or a prepare has gone out, and
  finds the end of the stream there: the request answers 500 at once.
  `ci/reuse.sh` shows it with every libpq now, against `ci/fakepg.py`,
  which ends the session but lets the write succeed; without the change
  that request answered 504 after its 10s on Rocky Linux 9 as well.

- **The build broke under clang with `-Werror`.**  clang could not see
  that the length a partial is put together into is always set before it
  is used, and `-Wconditional-uninitialized`, which nginx turns on for
  clang, made that an error: the FreeBSD job failed at
  `ngx_postgres_processor.c:368`.  It starts at 0 now.

- **Security: the default pool could run a request as another server
  line's user.**  `mode=single`, which is also what an upstream without
  `postgres_keepalive` gets, hands out whichever connection is in the
  pool.  In an upstream whose `postgres_server` lines log in differently,
  by `dbname=`, `user=` or `password=`, a request for one line could run
  logged in as the other line's role, on the other line's database,
  without anyone having set anything.  `ci/reuse.sh` shows it for both: the
  requests for the second line ran as the first line's role.  Such an
  upstream now matches by line, as `mode=multi` does, and says so with a
  `notice` at startup; an upstream whose lines all log in alike works as
  before, and no configuration stops loading.

- **Security: `mode=multi` could run a request as another server line's
  user.**  The pool looked a connection up by the server's address alone.
  Two `postgres_server` lines on the same server with another `dbname=` or
  `user=` shared their connections, so a request for one line could run
  logged in as the other line's role, on the other line's database, with
  its rights.  `ci/reuse.sh` sends six requests round robin through two
  such lines, as two roles on two databases: the three for the second line
  ran as the first line's role.  A pooled connection now remembers the
  line it was opened for, and `mode=multi` hands it only to a request for
  that line; each line keeps reusing its own connection.  The README said
  `mode=multi` matched by database and user, which it did not, and it now
  says what `mode=single` does: it hands out any pooled connection and is
  meant for an upstream whose lines all log in alike.

- **Two empty strings went to `memcpy()` as NULL.**  An option that
  `postgres_server` was not given, the password above all, has no data
  at all, and building the connection string with `%V` handed that NULL
  to `memcpy()` with a length of 0: undefined behaviour on every new
  connection, which UBSan reports.  Behind it, only visible once the
  first was gone, the request's `u->uri`, which the module never set and
  nginx writes into every error line about the request.  Both are empty
  strings now.  The sanitizer job opens connections through `ci/pool.sh`
  with UBSan stopping at its first report, which failed on both.

- **The pool wrote past a Unix socket's address.**  The pool kept the
  server's address in a `struct sockaddr`, sixteen bytes, and a Unix
  socket's address is 110.  The first time a connection went back to the
  pool, all of it was copied in, over the address length and the start of
  the table of statements prepared on that connection: the statement
  prepared on the first request was gone from the table, and the next one
  failed with `prepared statement "ngxp0" already exists` and went out
  unprepared.  The address length the copy left behind was 0, so
  `mode=multi`, which looks a pooled connection up by its address, never
  found one again and opened a new connection for every request.  ASan
  does not see either, the copy stays inside the pool's entry.  Both
  structures now hold a `struct sockaddr_storage`, and `ci/reuse.sh` runs
  both modes over the socket.

- **A pooled connection that could not take its query killed the worker.**
  A connection taken from the pool was given its query from inside the
  peer's `get()`, which nginx calls in the middle of
  `ngx_http_upstream_connect()`.  When the query could not be sent, the
  module ended the request right there and closed the connection, and
  nginx went on with the connection `get()` had handed it: NULL, signal 11
  at `c->requests++`.  It takes a server that ended the session while the
  connection sat in the pool, with the pool reading the server's last
  message but not yet the end of the stream; over a Unix socket the query
  then fails at once.  `ci/reuse.sh` builds exactly that, and ASan reports
  the SEGV in `ngx_http_upstream_connect()` every time.

  `get()` now only says the connection is there and posts its write event,
  as for a fresh connection the module's write handler sends the query in
  the next step, and an error there ends the request the ordinary way.  The
  request on the dead connection still answers 500; the worker lives on,
  and the next request gets a new connection.

- **`select *` under a prepared statement failed after the table changed.**
  A prepared statement keeps the result columns it was planned with, and
  once the table gained or lost a column the server refused to run it:
  `cached plan must not change result type`, a 500, once on every pooled
  connection that had prepared it.  The module recognises that error by
  its SQLSTATE `0A000` together with the server function that raises it,
  `RevalidateCachedQuery`, which hold whatever language the server answers
  in, and only for a statement it sent by name.  It sets that statement
  aside, waits until the server is ready again and prepares the query
  anew in another slot, once per request and within the one timeout the
  request has.  Nothing ran the first time, so nothing runs twice.

- **A prepared query with more than 30 parameter names wrote past three
  arrays.**  The names, types and values of a query's parameters go into
  arrays of 30, and nothing counted: the thirty-first name was written
  past the end of all three, the names on the stack.  ASan reports a
  stack-buffer-overflow in `generate_prepared_query()` for a `$sql` with 31
  names.  A query in the configuration with more than 30 is refused when
  nginx starts now, and one that gets more through `$sql` or a partial
  answers 500 with a line in the error log.

- **The parser of a prepared query read past its end.**  It looked one and
  two bytes ahead for a colon, ran to the end of a name without looking
  where the query ended, and copied the tail with one byte more than it
  had.  A query written straight into the configuration ends in the NUL
  the configuration parser leaves behind, which is why the suite never
  noticed; one with a variable in it, or one from `$sql`, is put together
  in a buffer of exactly its length.  ASan reports a heap-buffer-overflow
  in `is_variable_character()` for
  `:select ... where name <> '$arg_not' and id = :i:arg_id`.  Every look
  ahead stops at the end of the query now, and a parameter name is kept as
  a copy with a NUL after it, because later names are compared against it
  with `strncmp()`.

- **The two forms that build a prepared query out of variables killed the
  worker.**  `:list` takes the query from `$sql`, and `:@:key` puts in the
  value under `key` of a JSON object in `$meta`.  Neither looked at what
  `ngx_http_get_variable()` handed back: a missing `$sql` was read through
  whatever the unset value held, and a missing `$meta` or key returned NULL
  into `strlen()`.  Signal 11 in each case.  The partial was also written
  into a buffer as long as the partial as written, so a `$variable` in it
  whose value was longer than its name wrote past the end, and a partial
  that named itself recursed until the stack ran out.  ASan named all four.

  Each now answers 500 with a line in the error log that names the
  variable or the key, and nothing taken from the request.  The query is
  built where the peer is set up, before any connection, because that is
  the one place a 500 can still end the request cleanly.  A partial is
  measured and written within the same bounds and put together once per
  request, and partials nest eight deep at most.

  The partials stay what they always were, SQL.  The module reads a
  partial like the rest of the query, `:name` parameters included, so a
  partial is a piece of query and not a value, and a `$variable` in it is
  still put in as it stands.  The README now says that `$sql` and `$meta`
  have to come from a source trusted as much as the configuration.

- **Two prepared queries with the same hash were one statement.**  A
  connection remembered what it had prepared by `ngx_hash_key()` of the
  query and named the statement after that hash, and the hash is
  key * 31 + byte: `Aa` and `BB` give the same value.  Two locations whose
  queries differed only there shared one entry on a pooled connection, and
  whichever came second ran the statement of the first, answering with the
  other location's rows and no error anywhere.  An entry keeps the query
  text now, in the pool of the connection it belongs to; the hash only
  finds the candidates, and a statement is named after its slot in the
  table, which no other statement on that connection shares.

- **A statement prepared for the first time stopped the whole worker.**  The
  README said the module never waits on the database, and everywhere else
  that held.  But a query sent down the prepared path, one that starts with
  a colon, was prepared with `PQprepare()`, which waits for the server's
  answer: the first time a connection saw such a query, the worker stood
  still until the server had parsed it, and every other request on that
  worker waited with it, a plain `return 200` included.
  `postgres_result_timeout` could not fire meanwhile either, and a client
  that went away went unnoticed.

  `ci/prepare.sh` measures it.  It runs one worker, holds the prepare up
  behind a table lock and asks an independent location meanwhile: before,
  that location got no answer within five seconds, for as long as the lock
  was held; now it answers in under a millisecond.  The prepare is sent
  with `PQsendPrepare()` and its answer read in the event loop like any
  other result.  The timeout, a client that goes away and a server that
  ends the connection are handled during the prepare as during a query,
  and the statement is remembered on the connection only once the server
  has said it is there.  The result timeout is now one wait for the whole
  request, prepare included, rather than starting again for the query.

- CI: the Test::Nginx cache is now keyed by the Perl build, not just by
  the runner OS.  When the hosted image moved to Ubuntu 26.04 the cached
  `~/perl5` tree was restored against a new interpreter and every test
  file died before its first assertion with `loadable library and perl
  binaries are mismatched`, taking Build & Test, A/UBSan and Valgrind
  down together.

### Added

- The prepared path is written down and tested.  A query that starts with a
  colon binds `:name` as the variable `$name`, with a type letter in
  `:i:name` and the rest of the syntax the README now lists; none of it was
  documented, and before this release no test sent a query down it.
  `t/prepared.t` covers every type letter, a name used twice, a missing
  variable, a cast, a value that would break the query if it were spliced
  in, and what a pooled connection keeps: a statement prepared once and
  reused, a prepare that fails and leaves nothing behind, and a table
  dropped and created again under a prepared statement.

  What the tests found on the way is fixed above.

## 1.0.0 (2026-10-13)

### Fixed

- **`postgres_output hex` wrote past the end of its buffer.**  It takes the
  buffer at half the length of the value and then writes one byte per pair
  of characters *including a half pair at the end*, so any value of odd
  length that does not start with `\x` -- `select 'abc'` is enough -- put
  one byte into the request pool past where it was allowed to.  The length
  is computed from what is actually decoded now, an odd number of characters
  is refused as not being a hex string, and the check that would have said
  so in the first place is no longer commented out.

- **`postgres_output json` had the same disagreement in the other
  direction.**  The pass that counts bytes and the pass that writes them
  used different conditions: the writing pass quotes a value of no length
  whatever its type, the counting pass did not.  An `int2vector` is type 22,
  inside the range both passes treat as numeric, and it is empty whenever it
  holds no elements -- `select ''::int2vector` -- so two quotes were written
  that nobody had counted.

- `ngx_http_get_variable()` was dereferenced without checking for NULL, in
  the block that copies column names into the parent request's variables.
  It returns NULL when a variable's own `get_handler` fails or when it
  cannot allocate, and every caller in nginx checks for that.  The
  `ngx_palloc()` next to it was unchecked as well.

- A `postgres_rewrite` entry was used before it was filled in.
  `ngx_array_push()` hands back whatever was in that memory, and the
  directive sets only `key` and `status`: `location` is assigned only when
  the third argument is *not* a status code, so for every ordinary
  `postgres_rewrite <condition> <status>` it stayed as it was found.
  `ngx_postgres_rewrite()` then reads `location.len` on every match, and
  acts on a pointer from the same memory if that length looks non-zero.
  valgrind named it exactly: "Conditional jump or move depends on
  uninitialised value(s)".

  Noticed while reading that code, not changed: a third argument that is not
  a status code is silently taken as a redirect target, and `status` is then
  left at what `ngx_atoi()` returned for it.  Upstream refused such an
  argument -- the `return NGX_CONF_ERROR` is still there, commented out.

- **`postgres_escape` killed the worker on nginx 1.30.4 and later**, in the
  rewrite phase of the first request that reached a location using it, and
  with `master_process off` not even a signal was logged.

  This function builds rewrite-module codes by hand, which means it carries
  a copy of nginx's `ngx_http_rewrite_value()` -- and a copy from 2017.  Up
  to 1.30.3 and 1.31.2, `ngx_http_script_complex_value_code()` both
  allocated the buffer and left the finished value on the script engine's
  stack.  The fix for CVE-2026-42533 -- a heap buffer overflow in that
  engine, with the `map` directive and with non-cacheable variables -- split
  the two apart, and the push onto the stack moved into a new
  `ngx_http_script_complex_value_end_code` that has to be appended after the
  value is compiled.

  Without it nothing is pushed, and `ngx_postgres_escape_string()`, which
  reads `e->sp - 1`, reads and then writes one slot below the base of that
  stack.  The end code is appended now, guarded by version: the stable
  branch got it in 1.30.4, the mainline one in 1.31.3.

  The deeper problem is not fixed and is worth naming: this module mirrors
  nginx's private `ngx_http_rewrite_loc_conf_t` and reimplements one of its
  static functions.  Every nginx release can break that, and this is the
  second time it has.

- **Every request answered 502 on nginx 1.30 and later.**  That release
  brought the change "now the keepalive directive in the upstream block is
  enabled by default", and its keepalive module walks every explicit
  upstream in its `init_main_conf`: an upstream that says nothing about
  keepalive is no longer left alone, because `max_cached` arrives unset and
  that code reads unset as "use 32", not as "off".  It then replaces
  `uscf->peer.init` with its own.

  For this module that is fatal.  A connection here is not a socket, it is a
  `PGconn` with a state machine on it, and a request handed a connection out
  of nginx's cache gets a socket this module knows nothing about.  The module
  notices -- that is what `ngx_postgres_upstream_is_my_peer()` is for -- and
  answers 502 with "postgres: trying to connect to something that is not
  PostgreSQL database".

  A module's `postconfiguration` runs after every `init_main_conf`, so the
  peer is claimed back there.  nginx's keepalive cache stays allocated and
  unused, which costs a few hundred bytes per upstream and nothing else;
  this module has its own pool, `postgres_keepalive`, which knows what a
  connection here actually is.

- The module did not build with gcc 12 or later.  `if (pgdt->statements)`
  asks whether an array inside a structure is NULL, which it never is, and
  `-Werror=address` refuses the comparison.  Behind that one line were two
  more things:

  - **The table of prepared statements wrote past its end.**  It holds 256
    hashes per connection; the search loop leaves its index at 256 when
    nothing matched and nothing is free, and the old code then assigned to
    `statements[256]`, on top of whatever the structure keeps after it.  A
    connection that had seen 256 distinct queries was enough to trigger it.
    A query now goes out with its parameters when the table is full, which
    is what the other branch of that `if` always did -- and that branch had
    never run, because the condition could not be false.

  - **`PQprepare` leaked its result and its failures were ignored.**  Every
    statement prepared leaked a `PGresult`, and a `PQprepare` that failed
    still had its hash written into the table, after which every later
    request on that connection asked the server for a statement it does not
    have.  The result is freed, a failure is logged and not remembered, and
    the query goes out with its parameters instead.

- `postgres_output json` put a NUL byte after the closing bracket and
  counted it in `Content-Length`, so what a client received was not JSON.
  Both paths did it -- the array and the single `json` column that is passed
  through -- and it came from a pair of debugging `fprintf("%s")` calls that
  sat at the end of that function and needed a terminated string.  The
  calls were commented out; the byte they needed stayed.

### Changed

- `config` no longer pretends to detect a libpq version.  Six probes for
  9.1 through 9.6 sat at the end of it, every one guarded by
  `if [ $ngx_found = no ]` *after* the search above had already set it to
  `yes`, so none of them ever ran; the version they would have found went
  into a variable nothing reads; and the error that followed -- "unable to
  detect version of the libpq library" -- could never appear.  Every PQ
  function this module calls has been in libpq since 8.0.

- `config` asks `pg_config` before it starts guessing paths, which is the
  answer on any system with a PostgreSQL client installed, FreeBSD
  included.  The FreeBSD port carries a patch that rewrites a hardcoded
  `/usr/local` in that file with the package prefix; it does not need to any
  more.

- A loadable build puts libpq on this module's own link line rather than
  into `CORE_LIBS`, where it would be linked into every other dynamic module
  of the same build as well.

### Added

- A note worth writing down, because it cost two rounds here and would cost
  anyone else the same: **a `return` in a location with a content handler
  fires in the rewrite phase**, so the handler never runs.  Ten blocks and
  two cases in `ci/pool.sh` used `return 204` to get a response with no
  body; none of them asked the database anything, and `ci/pool.sh` reported
  ten slow requests answering instantly as a pass.  `postgres_output none`
  is the way to say "no body" -- the module then answers 200 with an empty
  one.

- A test suite that needs nothing but nginx, this module and a PostgreSQL.
  The one that came with the module needs `ngx_echo`, `ngx_rds_json`,
  `ngx_eval` and `ngx_form_input`: four foreign modules to ask this one a
  question, and the reason is historical -- the original answered in `rds`
  format only, and reading that needs `ngx_rds_json`.  This fork has
  `postgres_output json`, so it does not.

  49 blocks over three files: the output handlers and the variables, what
  `postgres_rewrite` does with rows, changes and errors, and what happens
  when the query, the database or the configuration will not do what was
  asked.

- `ci/postgres.sh`, which starts a cluster of its own in `ci-work/` with the
  rows the suite expects and throws it away with that directory.  It does
  not touch a system cluster and leaves an already running server on its
  port alone.  Two things make it longer than it looks: `initdb` refuses to
  run as root and the FreeBSD job does run as root, so there the cluster is
  created as the `postgres` user the server package brings; and the server
  binaries are not on the path on Debian and its relatives, where they live
  under `/usr/lib/postgresql/<version>/bin`.

- `ci/pool.sh` and a workflow of its own, for the half the suite cannot
  reach.  Test::Nginx sends a request and waits for the answer, so the
  keepalive pool is never under pressure in `t/`: a module that opened a
  connection per request and never gave one back would pass every block
  there and take a database down in production.  Forty requests arrive at
  once through a pool of two, then `pg_stat_activity` is asked how many
  connections are left, and `overflow=reject` is checked for the 503 it
  promises.

- The reload gate asks the database through the module, so a reload that
  dropped the module answers 404 and one that lost the pool answers 502.
  The pool is also why the gate matters here: it holds connections open
  across a reload, and a cycle that leaked one shows up in the master's
  descriptor count, which `ci/reload.sh` counts after every round.

- The scaffolding the other modules in this organization carry: a version
  and digest pin for every build input, the release matrix, the FreeBSD
  virtual machine, A/UBSan, valgrind, CodeQL, shellcheck and actionlint.

- A README that documents what this fork added where the old one did not.
  `json` is named in a list of the fork's features but is missing from the
  syntax line of `postgres_output` itself, and `hex` appears nowhere at all.
  `errors` and `no_errors` are described as looking for `error:` in a json
  response, which is one of two things they do: a column whose name starts
  with `error`, with a value in the first row, is the other and the usual
  one.  And neither pair is about a query that failed -- that answers 500
  and never reaches a rewrite.
