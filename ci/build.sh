#!/bin/sh
#
# Build an nginx that carries this module.  The continuous integration
# workflow runs this, and so can you:
#
#     ci/build.sh 1.31.6 /tmp/nginx-test
#     ci/postgres.sh
#     TEST_NGINX_BINARY=/tmp/nginx-test/sbin/nginx prove -r t/
#     ci/pool.sh /tmp/nginx-test/sbin/nginx
#
# usage: ci/build.sh <version> <install prefix> [mode]
#
# A version that starts with "freenginx-" builds freenginx instead, from
# freenginx.org.  It reports a version of nginx's 1.30 line without all of
# that line's interfaces, so it is a build of its own and not one more
# nginx release.
#
#     static    the module built into the binary (the default)
#     dynamic   the module built as a loadable object
#
# nginx lands in $CI_WORK, ./ci-work by default, and is reused on a
# second run.  A warning from this module's own source fails the build.

set -eu

NGINX=${1:?nginx version missing}
PREFIX=${2:?install prefix missing}
MODE=${3:-static}

SRC=$(cd "$(dirname "$0")/.." && pwd)
WORK=${CI_WORK:-$SRC/ci-work}
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

case $NGINX in
freenginx-*)
	SERVER=freenginx
	NGINX=${NGINX#freenginx-}
	;;
*)
	SERVER=nginx
	;;
esac

# Every version, digest and commit comes from one file, so a run here pins
# exactly what a continuous integration run pins.  Deliberately not
# overridable from the environment: a version and the digest that proves it
# have to move together, and an override would separate them.
PINS=$SRC/.github/versions.env
[ -r "$PINS" ] || {
	echo "ci/build.sh: cannot read $PINS" >&2
	exit 1
}
# shellcheck source=../.github/versions.env
. "$PINS"

mkdir -p "$WORK"

tarball=$WORK/$SERVER-$NGINX.tar.gz
if [ "$SERVER" = freenginx ]; then
	url=https://freenginx.org/download/freenginx-$NGINX.tar.gz
else
	url=https://nginx.org/download/nginx-$NGINX.tar.gz
fi

# The digest is looked up by version, so building another release means
# writing its pin down first.  A missing pin is refused rather than waved
# through: a check that skips itself when it has nothing to compare against
# is not a check, it only looks like one.
if [ "$SERVER" = freenginx ]; then
	key=FREENGINX_$(echo "$NGINX" | tr . _)_SHA256
else
	key=NGINX_$(echo "$NGINX" | tr . _)_SHA256
fi
eval "want=\${$key:-}"
if [ -z "$want" ]; then
	echo "ci/build.sh: no sha256 for $SERVER $NGINX in $PINS" >&2
	echo "ci/build.sh: harvest one with" >&2
	echo "    ci/fetch-verify.sh $url - $tarball" >&2
	exit 1
fi

"$SRC/ci/fetch-verify.sh" "$url" "$want" "$tarball"

rm -rf "$WORK/$SERVER-$NGINX"
tar xzf "$tarball" -C "$WORK"

case $MODE in
static)
	how=--add-module
	;;
dynamic)
	how=--add-dynamic-module
	;;
*)
	echo "ci/build.sh: unknown mode \"$MODE\"" >&2
	exit 2
	;;
esac

cd "$WORK/$SERVER-$NGINX"

# the sanitizer workflow builds through this script as well, so that
# there is one build path and not two that drift apart
set --
if [ -n "${CI_CC_OPT:-}" ]; then
	set -- "$@" --with-cc-opt="$CI_CC_OPT"
fi
if [ -n "${CI_LD_OPT:-}" ]; then
	set -- "$@" --with-ld-opt="$CI_LD_OPT"
fi

echo "--- configure ($MODE) ---"
# Nothing beyond --with-debug: the module brings its own protocol and the
# suite needs no other nginx module to ask it anything.  libpq is found by
# the addon's own config, which asks pg_config first.
./configure --prefix="$PREFIX" --with-debug \
	"$how=$SRC" "$@" > "$WORK/configure-$SERVER-$NGINX.log" 2>&1 ||
	{ tail -30 "$WORK/configure-$SERVER-$NGINX.log"; exit 1; }

echo "--- make -j$JOBS ---"
make -j"$JOBS" > "$WORK/make-$SERVER-$NGINX.log" 2>&1 ||
	{ tail -40 "$WORK/make-$SERVER-$NGINX.log"; exit 1; }

if grep -E "ngx_postgres_[a-z_]+\.c.*warning" "$WORK/make-$SERVER-$NGINX.log"; then
	echo "ci/build.sh: the compiler warned about this module, see above" >&2
	exit 1
fi

make install > /dev/null
"$PREFIX/sbin/nginx" -v
