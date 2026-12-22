#!/bin/sh
#
# Use the keepalive pool over the server's Unix socket: find a pooled
# connection again, keep its prepared statements, and survive one whose
# server has gone away.
#
# The pool used to keep the server's address in a struct sockaddr, sixteen
# bytes, and a Unix socket's address is longer.  Putting a connection back
# wrote all of it, over the rest of the pool's entry and into the table of
# the statements prepared on that connection; mode=multi, which looks the
# connection up by that address, then never found it again.  So first, in
# both modes: the second request has to run on the backend of the first,
# and a prepared query sent twice has to find its statement.
#
# A connection taken from the pool used to be given its query from inside
# the peer's get(), which nginx calls while it is still in the middle of
# setting up the upstream connection.  When the query could not even be
# sent, the module ended the request right there, closed the connection,
# and nginx then went on with the connection it had just been handed:
# NULL, and the worker died on signal 11.
#
# Sending fails at once only when the socket says so, and over TCP it does
# not: the first write to a server that has closed its end succeeds, and
# the failure shows up later as a read.  Over a Unix socket the write fails
# with EPIPE at once.  So this script talks to the server over its socket,
# and puts it in exactly that state:
#
#   - one request, which leaves its connection in the pool;
#   - the worker stopped with SIGSTOP, so that it sees nothing for now;
#   - pg_terminate_backend() on that connection's backend, and a wait until
#     the backend process is gone.  The server's last word, a FATAL, and
#     the end of the stream are both waiting on the socket by then;
#   - SIGCONT.  The pool's idle handler is woken once, reads the FATAL and
#     hands it to libpq, which does not look for the end of the stream
#     after a read that brought data.  The connection stays in the pool,
#     and libpq still thinks it is good;
#   - the next request takes it, and the write fails.
#
# That request may fail; a connection can die in the pool.  The worker may
# not, and the request after it has to be answered on a new connection.
#
# Whether the write fails at once is up to libpq, though.  The libpq 13 of
# Rocky Linux 9 says so while the query is sent; the libpq of the GitHub
# runners takes the write for a success and keeps the error for the next
# read.  The module then waited for the socket to become readable, which
# it had been since before the query, and epoll does not say so twice:
# the request waited out postgres_result_timeout and answered 504.  So the
# same once more against ci/fakepg.py, which ends the session with the
# same FATAL but leaves its socket open for writing, and the write
# succeeds with every libpq.  That request has to fail at once, not time
# out.
#
# Both keepalive modes are tried, each with a pool of its own: each has
# its own way out of the pool.
#
# Last, two server lines on the same socket, logged in as two roles on two
# databases, in three upstreams: mode=multi, no postgres_keepalive at all,
# which is mode=single by default, and mode=single said outright.  The pool
# used to hand a request for one line the connection the other one had
# opened, with the other role's rights: mode=multi because it compared the
# server's address only, mode=single because it compares nothing.  The
# requests alternate between the two lines, round robin, and each has to
# run as its own role, on its own database, and on the backend that line
# had before.
#
# usage: ci/reuse.sh <nginx binary>
#
# Needs the database ci/postgres.sh sets up, with its socket where that
# script puts it, and psql, curl, ps and pgrep.
#
#     REUSE_PORT            where nginx listens, 18542 by default; the
#                           socket of ci/fakepg.py is named after it too
#     REUSE_SOCKET_DIR      the server's socket directory, by default the
#                           one ci/postgres.sh starts it with
#     REUSE_LOAD_MODULE     ngx_postgres_module.so, for a loadable build
#     REUSE_VALGRIND        set to 1 to run nginx under valgrind
#     PGPORT, PGDATABASE    as for ci/postgres.sh

set -eu

NGINX=${1:?path to the nginx binary missing}
SRC=$(cd "$(dirname "$0")/.." && pwd)
WORK=${CI_WORK:-$SRC/ci-work}/reuse
SOCKDIR=${REUSE_SOCKET_DIR:-${CI_WORK:-$SRC/ci-work}/postgres/run}
PORT=${REUSE_PORT:-18542}
PGPORT=${PGPORT:-15432}
DB=${PGDATABASE:-ngxtest}

command -v curl > /dev/null || { echo "curl(1) is needed" >&2; exit 2; }
command -v pgrep > /dev/null || { echo "pgrep(1) is needed" >&2; exit 2; }
command -v python3 > /dev/null || { echo "python3(1) is needed" >&2; exit 2; }

PSQL=$(command -v psql 2>/dev/null) || true
if [ -z "$PSQL" ]; then
	for dir in $(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -rV); do
		[ -x "$dir/psql" ] && PSQL=$dir/psql && break
	done
fi
[ -n "$PSQL" ] || { echo "psql(1) is needed" >&2; exit 2; }

[ -S "$SOCKDIR/.s.PGSQL.$PGPORT" ] || {
	echo "ci/reuse.sh: no server socket at $SOCKDIR/.s.PGSQL.$PGPORT" >&2
	echo "ci/reuse.sh: start the server with ci/postgres.sh, or set REUSE_SOCKET_DIR" >&2
	exit 2
}

rm -rf "$WORK"
mkdir -p "$WORK/conf" "$WORK/logs" "$WORK/out" "$WORK/tmp" "$WORK/fake"

fail=0
note() {
	echo "  FAIL: $1" >&2
	fail=1
}

sql() {
	"$PSQL" -h 127.0.0.1 -p "$PGPORT" -U postgres -d "$DB" -X -q -t -A \
		-v ON_ERROR_STOP=1 -c "$1"
}

# wait_for <tenths of a second> <command...>: poll until the command
# succeeds, give up after the bound.
wait_for() {
	left=$1
	shift
	while [ "$left" -gt 0 ]; do
		if "$@"; then
			return 0
		fi
		sleep 0.1
		left=$((left - 1))
	done
	return 1
}

# --------------------------------------------------------------- the nginx

ngx_user=
if [ "$(id -u)" = 0 ]; then
	ngx_user="user root $(id -gn);"
fi

ngx_load=
if [ -n "${REUSE_LOAD_MODULE:-}" ]; then
	ngx_load="load_module $REUSE_LOAD_MODULE;"
fi

locations=
for mode in single multi; do
	locations="$locations
        location = /$mode/pid {
            postgres_pass $mode;
            postgres_query \"select pg_backend_pid()\";
            postgres_output value;
        }

        location = /$mode/prepared {
            postgres_pass $mode;
            postgres_query \":select pg_backend_pid() where 1 = :i:arg_n\";
            postgres_output value;
        }

        location = /$mode/statements {
            postgres_pass $mode;
            postgres_query \"select count(*) from pg_prepared_statements\";
            postgres_output value;
        }

        location = /fake/$mode/pid {
            postgres_pass fake_$mode;
            postgres_query \"select pg_backend_pid()\";
            postgres_output value;
            postgres_result_timeout 10s;
        }
"
done

for roles in multi default single; do
	locations="$locations
        location = /roles/$roles {
            postgres_pass roles_$roles;
            postgres_query \"select current_user || ' ' || current_database()
                            || ' ' || pg_backend_pid()\";
            postgres_output value;
        }
"
done

cat > "$WORK/conf/nginx.conf" <<EOF
$ngx_load
$ngx_user
daemon off;
master_process on;
worker_processes 1;
pid $WORK/logs/nginx.pid;
error_log $WORK/logs/error.log info;
events { worker_connections 64; }
http {
    access_log off;
    client_body_temp_path $WORK/tmp/cb;
    proxy_temp_path $WORK/tmp/px;
    fastcgi_temp_path $WORK/tmp/fc;
    uwsgi_temp_path $WORK/tmp/uw;
    scgi_temp_path $WORK/tmp/sc;
    default_type text/plain;

    upstream single {
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=$DB user=postgres;
        postgres_keepalive max=1 mode=single;
    }

    upstream multi {
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=$DB user=postgres;
        postgres_keepalive max=1 mode=multi;
    }

    upstream fake_single {
        postgres_server unix:$WORK/fake port=$PORT dbname=fake user=fake;
        postgres_keepalive max=1 mode=single;
    }

    upstream fake_multi {
        postgres_server unix:$WORK/fake port=$PORT dbname=fake user=fake;
        postgres_keepalive max=1 mode=multi;
    }

    upstream roles_multi {
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=$DB user=ci_reuse_a;
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=postgres user=ci_reuse_b;
        postgres_keepalive max=2 mode=multi;
    }

    upstream roles_default {
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=$DB user=ci_reuse_a;
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=postgres user=ci_reuse_b;
    }

    upstream roles_single {
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=$DB user=ci_reuse_a;
        postgres_server unix:$SOCKDIR port=$PGPORT dbname=postgres user=ci_reuse_b;
        postgres_keepalive max=2 mode=single;
    }

    server {
        listen 127.0.0.1:$PORT;

        location = /alive {
            return 200 'alive';
        }

$locations
    }
}
EOF

# The two roles of the last case; the cluster ci/postgres.sh sets up trusts
# every local login.
sql "drop role if exists ci_reuse_a" > /dev/null
sql "drop role if exists ci_reuse_b" > /dev/null
sql "create role ci_reuse_a login" > /dev/null
sql "create role ci_reuse_b login" > /dev/null

"$NGINX" -t -c "$WORK/conf/nginx.conf" -p "$WORK" > "$WORK/out/t.log" 2>&1 ||
	{ cat "$WORK/out/t.log"; exit 1; }

python3 "$SRC/ci/fakepg.py" "$WORK/fake" "$PORT" > "$WORK/out/fakepg.out" 2>&1 &
fake_pid=$!

if [ "${REUSE_VALGRIND:-0}" = 1 ]; then
	set -- valgrind -q --leak-check=full \
		--suppressions="$SRC/valgrind.suppress" \
		--log-file="$WORK/out/valgrind.%p.log" "$NGINX"
else
	set -- "$NGINX"
fi
"$@" -c "$WORK/conf/nginx.conf" -p "$WORK" > "$WORK/out/nginx.out" 2>&1 &
ngx_pid=$!

stopped=
cleanup() {
	if [ -n "$stopped" ]; then
		kill -CONT "$stopped" 2>/dev/null || true
	fi
	if [ -f "$WORK/logs/nginx.pid" ]; then
		kill -QUIT "$(cat "$WORK/logs/nginx.pid")" 2>/dev/null || true
	fi
	wait "$ngx_pid" 2>/dev/null || true
	kill "$fake_pid" 2>/dev/null || true
	wait "$fake_pid" 2>/dev/null || true
	sql "drop role if exists ci_reuse_a" > /dev/null 2>&1 || true
	sql "drop role if exists ci_reuse_b" > /dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 1' INT TERM

answers() {
	[ "$(curl -s --max-time 2 "http://127.0.0.1:$PORT/alive" 2>/dev/null)" = alive ]
}
fake_up() {
	[ -S "$WORK/fake/.s.PGSQL.$PORT" ]
}
wait_for 100 fake_up || {
	cat "$WORK/out/fakepg.out" >&2
	echo "ci/reuse.sh: ci/fakepg.py did not come up" >&2
	exit 1
}

wait_for 600 answers || {
	cat "$WORK/out/nginx.out" "$WORK/logs/error.log" >&2 2>/dev/null
	echo "ci/reuse.sh: nginx did not come up" >&2
	exit 1
}

# ---------------------------------------------------------------- helpers

# get <name> <path>: one request, its status code in out/<name>.code and
# its body in out/<name>.body.
get() {
	curl -s --max-time 30 -o "$WORK/out/$1.body" -w '%{http_code}' \
		"http://127.0.0.1:$PORT$2" > "$WORK/out/$1.code" 2>/dev/null || true
}

code() {
	cat "$WORK/out/$1.code" 2>/dev/null || true
}

body() {
	cat "$WORK/out/$1.body" 2>/dev/null || true
}

worker() {
	pgrep -P "$(cat "$WORK/logs/nginx.pid")" | head -1
}

# alive <pid>: the worker is still the one that was there.  Asked only
# after /alive has been answered: a worker that died has been reaped by the
# master by the time another one answers, and until then pgrep would still
# list it.
alive() {
	answers && ps -p "$1" > /dev/null 2>&1
}

gone() {
	! ps -p "$1" > /dev/null 2>&1
}

# ended <session>: ci/fakepg.py has ended that session
ended() {
	[ "$(cat "$WORK/fake/ended" 2>/dev/null)" = "$1" ]
}

# said_fatal <n>: the FATAL is in the log n times, once per case so far
said_fatal() {
	[ "$(cat "$WORK/logs/error.log" "$WORK/out/nginx.out" 2>/dev/null |
		grep -c 'terminating connection due to administrator command')" -ge "$1" ]
}

# ---------------------------------------------------------------- the cases

cases=0
for mode in single multi; do

cases=$((cases + 1))

echo "--- mode=$mode: the pool finds its connection again ---"

# The prepared query comes first, on a connection the pool has not had
# yet: what used to spill over the pool's entry did its damage when the
# connection went back for the first time, and only then.
get "$mode-prep1" "/$mode/prepared?n=1"
get "$mode-prep2" "/$mode/prepared?n=1"
get "$mode-count" "/$mode/statements"
backend=$(body "$mode-prep1")
case $backend in
'' | *[!0-9]*)
	note "the first request answered $(code "$mode-prep1") \"$backend\", not a backend pid"
	continue
	;;
esac
if [ "$(body "$mode-prep2")" = "$backend" ] &&
	[ "$(body "$mode-count")" = 1 ]
then
	echo "  a prepared query ran twice on backend $backend, one statement there"
else
	note "prepared twice: on backend $backend and \"$(body "$mode-prep2")\"," \
		"\"$(body "$mode-count")\" statements on the last one"
fi
if grep -E 'already exists|does not exist' "$WORK/logs/error.log"; then
	note "the pool lost track of the statements on the connection"
fi

get "$mode-pid" "/$mode/pid"
if [ "$(body "$mode-pid")" = "$backend" ]; then
	echo "  and a plain query after them ran on it as well"
else
	note "the plain query ran on backend \"$(body "$mode-pid")\", not $backend"
fi

echo "--- mode=$mode: the server goes away under a pooled connection ---"

w=$(worker)
[ -n "$w" ] || { note "no worker to stop"; continue; }

kill -STOP "$w"
stopped=$w

sql "select pg_terminate_backend($backend)" > /dev/null
wait_for 100 gone "$backend" ||
	note "backend $backend was still there 10s after pg_terminate_backend()"

kill -CONT "$w"
stopped=

# The idle handler hands the FATAL to libpq, whose notice processor writes
# it to stderr, which nginx has put into its error log.
wait_for 100 said_fatal "$cases" ||
	echo "  (the idle handler did not log the FATAL; going on all the same)"

get "$mode-dead" "/$mode/pid"
case $(code "$mode-dead") in
200 | 500 | 502)
	echo "  the request on the dead connection answered $(code "$mode-dead")"
	;;
*)
	note "the request on the dead connection got \"$(code "$mode-dead")\""
	;;
esac

if alive "$w"; then
	echo "  worker $w is still there"
else
	note "worker $w is gone after the request on the dead connection"
fi

get "$mode-next" "/$mode/pid"
if [ "$(code "$mode-next")" = 200 ] && [ -n "$(body "$mode-next")" ] &&
	[ "$(body "$mode-next")" != "$backend" ]
then
	echo "  the next request was answered on backend $(body "$mode-next")"
else
	note "the next request answered $(code "$mode-next") \"$(body "$mode-next")\""
fi

echo "--- mode=$mode: the session ends, and the write still succeeds ---"

cases=$((cases + 1))

get "$mode-fake1" "/fake/$mode/pid"
get "$mode-fake2" "/fake/$mode/pid"
session=$(body "$mode-fake1")
if [ "$(code "$mode-fake1")" != 200 ] || [ -z "$session" ] ||
	[ "$(body "$mode-fake2")" != "$session" ]
then
	note "ci/fakepg.py: \"$session\" and \"$(body "$mode-fake2")\", not one session twice"
	continue
fi
echo "  two requests ran in session $session"

w=$(worker)
[ -n "$w" ] || { note "no worker to stop"; continue; }

kill -STOP "$w"
stopped=$w

rm -f "$WORK/fake/ended"
: > "$WORK/fake/end"
wait_for 100 ended "$session" ||
	note "ci/fakepg.py did not end session $session"

kill -CONT "$w"
stopped=
wait_for 100 said_fatal "$cases" ||
	echo "  (the idle handler did not log the FATAL; going on all the same)"

started=$(date +%s)
get "$mode-fakedead" "/fake/$mode/pid"
took=$(($(date +%s) - started))
case $(code "$mode-fakedead") in
500 | 502)
	echo "  the request in the ended session answered $(code "$mode-fakedead") after ${took}s"
	;;
*)
	note "the request in the ended session got \"$(code "$mode-fakedead")\" after ${took}s"
	;;
esac

if alive "$w"; then
	echo "  worker $w is still there"
else
	note "worker $w is gone after the request in the ended session"
fi

get "$mode-fakenext" "/fake/$mode/pid"
if [ "$(code "$mode-fakenext")" = 200 ] &&
	[ -n "$(body "$mode-fakenext")" ] &&
	[ "$(body "$mode-fakenext")" != "$session" ]
then
	echo "  the next request ran in session $(body "$mode-fakenext")"
else
	note "the next request answered $(code "$mode-fakenext") \"$(body "$mode-fakenext")\""
fi

done

for roles in multi default single; do

echo "--- $roles: two server lines on one socket, two roles ---"

# Round robin over the two lines, starting with the first: requests 1, 3
# and 5 are for ci_reuse_a on $DB, 2, 4 and 6 for ci_reuse_b on postgres.
first_a=
first_b=
for n in 1 2 3 4 5 6; do
	get "roles-$roles-$n" "/roles/$roles"
	who_user='' who_db='' who_pid=''
	# the body has no newline at its end, so read reports a failure
	read -r who_user who_db who_pid < "$WORK/out/roles-$roles-$n.body" || true
	if [ $((n % 2)) = 1 ]; then
		want="ci_reuse_a $DB"
	else
		want="ci_reuse_b postgres"
	fi
	if [ "$(code "roles-$roles-$n")" != 200 ] || [ "$who_user $who_db" != "$want" ]; then
		note "request $n, for $want, ran as \"$who_user $who_db\" ($(code "roles-$roles-$n"))"
		continue
	fi
	if [ $((n % 2)) = 1 ]; then
		: "${first_a:=$who_pid}"
		[ "$who_pid" = "$first_a" ] ||
			note "request $n ran on backend $who_pid, the first line had $first_a"
	else
		: "${first_b:=$who_pid}"
		[ "$who_pid" = "$first_b" ] ||
			note "request $n ran on backend $who_pid, the second line had $first_b"
	fi
done
if [ -n "$first_a" ] && [ -n "$first_b" ] && [ "$first_a" != "$first_b" ]; then
	echo "  six requests, each as its own role on its own database," \
		"on backends $first_a and $first_b"
fi

done

# The two upstreams that were left at mode=single say at startup that they
# match by line instead.
if [ "$(grep -c 'log in differently' "$WORK/logs/error.log")" -ge 2 ]; then
	echo "  the notice at startup names both mode=single upstreams"
else
	note "no notice at startup that mode=single matches by line here"
fi
if grep 'log in differently' "$WORK/logs/error.log" |
	grep -E 'upstream "(single|multi|roles_multi)"'
then
	note "the notice names an upstream it is not for"
fi

echo "--- nothing in the error log that should not be there ---"
if grep -E '\[alert\]|\[emerg\]|exited on signal|AddressSanitizer' \
	"$WORK/logs/error.log"
then
	note "the log carries an alert, an emerg or a worker that died"
else
	echo "  no alert, no emerg, no signal"
fi

if [ -f "$WORK/logs/nginx.pid" ]; then
	kill -QUIT "$(cat "$WORK/logs/nginx.pid")" 2>/dev/null || true
fi
wait "$ngx_pid" 2>/dev/null || true

if [ "${REUSE_VALGRIND:-0}" = 1 ]; then
	echo "--- what valgrind said ---"
	if grep -niE "invalid read|invalid write|definitely lost|indirectly lost|uninitialised|uninitialized value|conditional jump|mismatched free" \
		"$WORK"/out/valgrind.*.log
	then
		note "valgrind reported the lines above"
		cat "$WORK"/out/valgrind.*.log >&2
	else
		echo "  valgrind found nothing"
	fi
fi

if [ "$fail" -ne 0 ]; then
	echo >&2
	echo "--- the error log, last 60 lines ---" >&2
	tail -60 "$WORK/logs/error.log" >&2 2>/dev/null || true
fi

exit $fail
