#!/bin/sh
#
# Hold a query up inside the database and see whether the worker goes on
# answering everything else.
#
# The module is meant to drive libpq without ever waiting on it, so one
# worker with one slow query in flight still answers a location that has
# nothing to do with the database.  t/ cannot see whether that holds:
# Test::Nginx asks one question at a time, and a worker that stops for the
# length of a query answers that question just the same, only later.  So
# this script keeps one request waiting and asks a second one meanwhile.
#
# The wait is a lock, not a sleep.  The script holds an ACCESS EXCLUSIVE
# lock on a table of its own from a psql session, and every query here
# reads that table, so the server parks it.  A Parse message waits there as
# much as a plain query does, because parse analysis already takes its lock
# on the table.  pg_stat_activity then says the backend is waiting for a
# lock, which is the state to wait for, and the second request goes out only
# after that.  For as long as the lock is held a worker that waits on libpq
# cannot answer at all; it is not slower, it is silent.  So the deadline
# below can be roomy without making the check soft.
#
# usage: ci/prepare.sh <nginx binary>
#
# Needs the database ci/postgres.sh sets up, psql, curl and mkfifo.
#
#     PREPARE_PORT          where nginx listens, 18541 by default
#     PREPARE_DEADLINE      seconds the independent location gets, 5
#     PREPARE_LOAD_MODULE   ngx_postgres_module.so, for a loadable build
#     PREPARE_VALGRIND      set to 1 to run nginx under valgrind
#     PGPORT, PGDATABASE    as for ci/postgres.sh

set -eu

NGINX=${1:?path to the nginx binary missing}
SRC=$(cd "$(dirname "$0")/.." && pwd)
WORK=${CI_WORK:-$SRC/ci-work}/prepare
PORT=${PREPARE_PORT:-18541}
PGPORT=${PGPORT:-15432}
DB=${PGDATABASE:-ngxtest}
DEADLINE=${PREPARE_DEADLINE:-5}

command -v curl > /dev/null || { echo "curl(1) is needed" >&2; exit 2; }
command -v mkfifo > /dev/null || { echo "mkfifo(1) is needed" >&2; exit 2; }

PSQL=$(command -v psql 2>/dev/null) || true
if [ -z "$PSQL" ]; then
	for dir in $(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -rV); do
		[ -x "$dir/psql" ] && PSQL=$dir/psql && break
	done
fi
[ -n "$PSQL" ] || { echo "psql(1) is needed" >&2; exit 2; }

rm -rf "$WORK"
mkdir -p "$WORK/conf" "$WORK/logs" "$WORK/out" "$WORK/tmp"

fail=0
note() {
	echo "  FAIL: $1" >&2
	fail=1
}

sql() {
	PGOPTIONS='-c client_min_messages=warning' "$PSQL" -h 127.0.0.1 -p "$PGPORT" -U postgres -d "$DB" -X -q -t -A \
		-v ON_ERROR_STOP=1 -c "$1"
}

# wait_for <tenths of a second> <command...>: poll until the command
# succeeds, give up after the bound.  Every wait in here is on a state,
# never on a guess of how long something takes.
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

# ------------------------------------------------------------- the table

# A table nothing else uses, so that holding a lock on it stops only what
# this script sends.  The application_name lets the queries below tell the
# script's own sessions from the ones nginx opens.
PGAPPNAME=ci-prepare
export PGAPPNAME

sql "drop table if exists held"
sql "create table held as select 1 as id, 'held'::text as what"

lock_granted() {
	[ "$(sql "select count(*) from pg_locks l join pg_class c
	          on c.oid = l.relation
	          where c.relname = 'held' and l.mode = 'AccessExclusiveLock'
	          and l.granted")" = 1 ]
}

# How many sessions that are not ours wait for a lock in this database.
waiting() {
	sql "select count(*) from pg_stat_activity
	     where datname = '$DB' and wait_event_type = 'Lock'
	     and application_name <> 'ci-prepare'"
}

someone_waits() {
	[ "$(waiting)" -ge 1 ]
}

nobody_waits() {
	[ "$(waiting)" = 0 ]
}

lock_pid=
hold_lock() {
	rm -f "$WORK/lock.in"
	mkfifo "$WORK/lock.in"
	"$PSQL" -h 127.0.0.1 -p "$PGPORT" -U postgres -d "$DB" -X -q \
		-v ON_ERROR_STOP=1 < "$WORK/lock.in" > "$WORK/out/lock.log" 2>&1 &
	lock_pid=$!
	exec 3> "$WORK/lock.in"
	echo "begin; lock table held in access exclusive mode;" >&3
	wait_for 100 lock_granted || {
		cat "$WORK/out/lock.log" >&2
		echo "ci/prepare.sh: could not take the lock on held" >&2
		exit 1
	}
}

release_lock() {
	[ -n "$lock_pid" ] || return 0
	echo "commit;" >&3
	exec 3>&-
	wait "$lock_pid" || true
	lock_pid=
}

# --------------------------------------------------------------- the nginx

ngx_user=
if [ "$(id -u)" = 0 ]; then
	ngx_user="user root $(id -gn);"
fi

ngx_load=
if [ -n "${PREPARE_LOAD_MODULE:-}" ]; then
	ngx_load="load_module $PREPARE_LOAD_MODULE;"
fi

# One upstream per case.  Each case has to start on a connection that has
# never seen its statement, and a pool of its own is the plain way to say
# that; max=1 keeps whatever a case leaves behind where the next request
# of that case will find it.
upstreams=
for u in plain first timeout abort kill; do
	upstreams="$upstreams
    upstream $u {
        postgres_server 127.0.0.1:$PGPORT dbname=$DB user=postgres;
        postgres_keepalive max=1;
    }"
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
$upstreams

    server {
        listen 127.0.0.1:$PORT;

        location = /alive {
            return 200 'alive';
        }

        # The control: a plain query, which never was prepared.  If this
        # one fails, the harness is wrong and not the module.
        location = /plain {
            postgres_pass plain;
            postgres_query "select what from held where id = \$arg_id";
            postgres_output value;
        }

        # A leading colon is what sends a query down the prepared path.
        location = /first {
            postgres_pass first;
            postgres_query ":select what from held where id = :i:arg_id";
            postgres_output value;
        }

        location = /timeout {
            postgres_pass timeout;
            postgres_query ":select what || '-t' from held where id = :i:arg_id";
            postgres_result_timeout 1s;
            postgres_output value;
        }

        location = /abort {
            postgres_pass abort;
            postgres_query ":select what || '-a' from held where id = :i:arg_id";
            postgres_output value;
        }

        location = /kill {
            postgres_pass kill;
            postgres_query ":select what || '-k' from held where id = :i:arg_id";
            postgres_output value;
        }
    }
}
EOF

"$NGINX" -t -c "$WORK/conf/nginx.conf" -p "$WORK" > "$WORK/out/t.log" 2>&1 ||
	{ cat "$WORK/out/t.log"; exit 1; }

if [ "${PREPARE_VALGRIND:-0}" = 1 ]; then
	# -q, as Test::Nginx runs it: only what valgrind finds, no summaries,
	# which the grep below would otherwise take for findings
	set -- valgrind -q --leak-check=full \
		--suppressions="$SRC/valgrind.suppress" \
		--log-file="$WORK/out/valgrind.%p.log" "$NGINX"
else
	set -- "$NGINX"
fi
# Not under the script's application_name: nginx's own sessions are the
# ones the queries above look for.
PGAPPNAME=nginx-under-test "$@" -c "$WORK/conf/nginx.conf" -p "$WORK" \
	> "$WORK/out/nginx.out" 2>&1 &
ngx_pid=$!

cleanup() {
	release_lock
	if [ -f "$WORK/logs/nginx.pid" ]; then
		kill -QUIT "$(cat "$WORK/logs/nginx.pid")" 2>/dev/null || true
	fi
	wait "$ngx_pid" 2>/dev/null || true
	sql "drop table if exists held" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 1' INT TERM

answers() {
	[ "$(curl -s --max-time 2 "http://127.0.0.1:$PORT/alive" 2>/dev/null)" = alive ]
}
wait_for 600 answers || {
	cat "$WORK/out/nginx.out" "$WORK/logs/error.log" >&2 2>/dev/null
	echo "ci/prepare.sh: nginx did not come up" >&2
	exit 1
}

# ---------------------------------------------------------------- helpers

# start <name> <path> [curl options]: send a request in the background,
# its status code and total time land in out/<name>.code once it is over.
start() {
	name=$1
	path=$2
	shift 2
	curl -s "$@" -o "$WORK/out/$name.body" \
		-w '%{http_code} %{time_total}\n' \
		"http://127.0.0.1:$PORT$path" > "$WORK/out/$name.code" 2>&1 &
}

finished() {
	[ -s "$WORK/out/$1.code" ]
}

code() {
	cut -d' ' -f1 "$WORK/out/$1.code"
}

body() {
	cat "$WORK/out/$1.body" 2>/dev/null || true
}

# The independent location, with the deadline.  Prints the time it took.
probe() {
	start "$1" /alive --max-time "$DEADLINE"
	wait_for $((DEADLINE * 10 + 50)) finished "$1" || true
	if [ "$(code "$1")" = 200 ] && [ "$(body "$1")" = alive ]; then
		echo "  /alive answered in $(cut -d' ' -f2 "$WORK/out/$1.code")s" \
			"while the query waited"
	else
		note "/alive got no answer within ${DEADLINE}s while the query waited"
	fi
}

# held <case>: the query of that case is in the database and waiting.
held() {
	if wait_for 300 someone_waits; then
		return 0
	fi
	note "the $1 query never reached the database's lock queue"
	return 1
}

# ---------------------------------------------------------------- the cases

echo "--- control: a plain query waits, /alive must answer meanwhile ---"
hold_lock
start plain '/plain?id=1' --max-time 60
if held plain; then
	probe plain-alive
	finished plain && note "the plain query was answered while the lock was held"
fi
release_lock
wait_for 600 finished plain || true
if [ "$(code plain)" = 200 ] && [ "$(body plain)" = held ]; then
	echo "  and the plain query was answered once the lock went"
else
	note "the plain query answered $(code plain) \"$(body plain)\", not 200 \"held\""
fi

echo "--- a statement prepared for the first time waits in Parse ---"
hold_lock
start first '/first?id=1' --max-time 60
if held first; then
	probe first-alive
	finished first && note "the prepared query was answered while the lock was held"
fi
release_lock
wait_for 600 finished first || true
if [ "$(code first)" = 200 ] && [ "$(body first)" = held ]; then
	echo "  and the prepared query was answered once the lock went"
else
	note "the prepared query answered $(code first) \"$(body first)\", not 200 \"held\""
fi

echo "--- the same statement again, already prepared on the pooled connection ---"
start again '/first?id=1' --max-time 10
wait_for 150 finished again || true
if [ "$(code again)" = 200 ] && [ "$(body again)" = held ]; then
	echo "  answered from the statement prepared before"
else
	note "the second prepared request answered $(code again) \"$(body again)\""
fi
if grep -q 'does not exist' "$WORK/logs/error.log"; then
	note "the module asked for a statement the server does not have"
fi
if grep -q 'already exists' "$WORK/logs/error.log"; then
	note "the module prepared again what it had prepared before"
fi

echo "--- postgres_result_timeout runs out while the statement is prepared ---"
wait_for 300 nobody_waits || note "a session from before still waits for a lock"
hold_lock
start timeout '/timeout?id=1' --max-time 30
if held timeout; then
	probe timeout-alive
	wait_for $((DEADLINE * 10 + 50)) finished timeout || true
	if [ "$(code timeout)" = 504 ]; then
		echo "  timed out with 504 in $(cut -d' ' -f2 "$WORK/out/timeout.code")s," \
			"with the lock still held"
	else
		note "expected a 504 while the lock was held, got \"$(code timeout)\""
	fi
fi
release_lock
wait_for 300 finished timeout || true
start timeout-after '/timeout?id=1' --max-time 10
wait_for 150 finished timeout-after || true
if [ "$(code timeout-after)" = 200 ] && [ "$(body timeout-after)" = held-t ]; then
	echo "  and the next request on that upstream is answered"
else
	note "after the timeout: $(code timeout-after) \"$(body timeout-after)\""
fi

echo "--- the client goes away while the statement is prepared ---"
wait_for 300 nobody_waits || note "a session from before still waits for a lock"
hold_lock
start abort '/abort?id=1' --max-time 1
if held abort; then
	wait_for 150 finished abort || true
	probe abort-alive
fi
release_lock
start abort-after '/abort?id=1' --max-time 10
wait_for 150 finished abort-after || true
if [ "$(code abort-after)" = 200 ] && [ "$(body abort-after)" = held-a ]; then
	echo "  and the next request on that upstream is answered"
else
	note "after the abort: $(code abort-after) \"$(body abort-after)\""
fi

echo "--- the server ends the connection while the statement is prepared ---"
wait_for 300 nobody_waits || note "a session from before still waits for a lock"
hold_lock
start kill '/kill?id=1' --max-time 30
if held kill; then
	probe kill-alive
	sql "select pg_terminate_backend(pid) from pg_stat_activity
	     where datname = '$DB' and wait_event_type = 'Lock'
	     and application_name <> 'ci-prepare'" > /dev/null
	wait_for $((DEADLINE * 10 + 50)) finished kill || true
	case $(code kill) in
	500 | 502)
		echo "  answered $(code kill) once the connection was gone"
		;;
	*)
		note "expected a 500 or 502 after the connection was ended," \
			"got \"$(code kill)\""
		;;
	esac
fi
release_lock
start kill-after '/kill?id=1' --max-time 10
wait_for 150 finished kill-after || true
if [ "$(code kill-after)" = 200 ] && [ "$(body kill-after)" = held-k ]; then
	echo "  and the next request on that upstream is answered"
else
	note "after the ended connection: $(code kill-after) \"$(body kill-after)\""
fi

echo "--- nothing in the error log that should not be there ---"
if grep -E '\[alert\]|\[emerg\]|exited on signal' "$WORK/logs/error.log"; then
	note "the log carries an alert, an emerg or a worker that died"
else
	echo "  no alert, no emerg, no signal"
fi

# nginx has to be gone before valgrind's logs are complete
release_lock
if [ -f "$WORK/logs/nginx.pid" ]; then
	kill -QUIT "$(cat "$WORK/logs/nginx.pid")" 2>/dev/null || true
fi
wait "$ngx_pid" 2>/dev/null || true

if [ "${PREPARE_VALGRIND:-0}" = 1 ]; then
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
