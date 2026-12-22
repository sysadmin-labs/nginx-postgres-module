# vi:ft=perl
#
# The prepared path: a query that starts with a colon is sent as a prepared
# statement, and :name in it binds the nginx variable $name as a parameter.
#
# Reads the rows ci/postgres.sh puts in the database:
#
#     cats     (1, 'bob', 4), (2, NULL, 3), (3, 'tom', NULL)
#
# and the last block creates and drops a table "shape" of its own.
#
# The blocks at the end look at the connection rather than the answer.
# Prepared statements belong to a connection, the module keeps a table of
# the ones it prepared on each, and that table travels with the connection
# through the keepalive pool.  postgres_keepalive max=1 there makes every
# request of a block use the same connection, so what one request left in
# the table is what the next one finds.

use Test::Nginx::Socket 'no_plan';

repeat_each(2);

# The statement in slot n of a connection's table is called "ngxp<n>", and
# the first one a fresh connection prepares goes into slot 0.
our $impostor = 'ngxp0';

run_tests();

__DATA__

=== TEST 1: a parameter without a type is text
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select id from cats where name = :arg_name";
        postgres_output value;
    }
--- request
GET /t?name=tom
--- response_body chop
3



=== TEST 2: a typed parameter
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select name from cats where id = :i:arg_id";
        postgres_output value;
    }
--- request
GET /t?id=1
--- response_body chop
bob



=== TEST 3: every type letter, and what the server makes of it
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select concat_ws(',', pg_typeof(:t:arg_a), pg_typeof(:s:arg_b), pg_typeof(:i:arg_c), pg_typeof(:d:arg_d), pg_typeof(:n:arg_e), pg_typeof(:f:arg_f), pg_typeof(:b:arg_g), pg_typeof(:j:arg_h))";
        postgres_output value;
    }
--- request
GET /t?a=x&b=y&c=1&d=2&e=3&f=1.5&g=t&h=1
--- response_body chop
text,text,integer,integer,integer,double precision,boolean,json



=== TEST 4: the same name twice is one parameter
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select :i:arg_n + :i:arg_n";
        postgres_output value;
    }
--- request
GET /t?n=21
--- response_body chop
42



=== TEST 5: a variable that is not there is NULL
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select coalesce(:arg_none, 'was null')";
        postgres_output value;
    }
--- request
GET /t
--- response_body chop
was null



=== TEST 6: a double colon is a cast and is left alone
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select :i:arg_id::text || '!'";
        postgres_output value;
    }
--- request
GET /t?id=7
--- response_body chop
7!



=== TEST 7: a value is bound, never spliced into the query
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select count(*) from cats where name = :arg_name";
        postgres_output value;
    }
--- request
GET /t?name=x'or'1'='1
--- response_body chop
0



=== TEST 8: a pooled connection prepares a statement once and then reuses it
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
        postgres_keepalive max=1;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select name from cats where id = :i:arg_id";
        postgres_output value;
    }

    # a plain query, so that it does not count itself
    location = /count {
        postgres_pass pg;
        postgres_query "select count(*) from pg_prepared_statements";
        postgres_output value;
    }
--- request eval
["GET /t?id=1", "GET /t?id=3", "GET /count", "GET /t?id=1"]
--- response_body eval
["bob", "tom", "1", "bob"]
--- no_error_log
failed to prepare statement
does not exist



=== TEST 9: a prepare that fails leaves nothing behind on the connection
The connection already holds a statement under the very name the module is
going to ask for, so its prepare fails with "already exists" while the
query itself is fine and goes out with its parameters.  The connection
stays in the pool.  Had the failed prepare been remembered, the next request
would run the statement that is there, which answers "impostor".

The count at the end says the collision really happened: one statement on
the connection, the impostor.  Had the module picked another name, its own
would be there as well.  The deallocate first is for the second round of
repeat_each, which finds the impostor from the first one still on the
connection.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
        postgres_keepalive max=1;
    }
--- config eval
"
    location = /forget {
        postgres_pass pg;
        postgres_query \"deallocate all\";
        postgres_output none;
    }

    location = /impostor {
        postgres_pass pg;
        postgres_query \"prepare $::impostor (int) as select 'impostor'::text\";
        postgres_output none;
    }

    location = /t {
        postgres_pass pg;
        postgres_query \":select name from cats where id = :i:arg_id\";
        postgres_output value;
    }

    location = /count {
        postgres_pass pg;
        postgres_query \"select count(*) from pg_prepared_statements\";
        postgres_output value;
    }
"
--- request eval
["GET /forget", "GET /impostor", "GET /t?id=1", "GET /t?id=3", "GET /t?id=1", "GET /count"]
--- response_body eval
["", "", "bob", "tom", "bob", "1"]
--- no_error_log
[alert]



=== TEST 10: a table dropped and created again under a prepared statement
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
        postgres_keepalive max=1;
    }
--- config
    location = /drop {
        postgres_pass pg;
        postgres_query "drop table if exists shape";
        postgres_output none;
    }

    location = /old {
        postgres_pass pg;
        postgres_query "create table shape as select 1 as id, 'old'::text as what";
        postgres_output none;
    }

    location = /new {
        postgres_pass pg;
        postgres_query "create table shape as select 1 as id, 'new'::text as what";
        postgres_output none;
    }

    location = /t {
        postgres_pass pg;
        postgres_query ":select what from shape where id = :i:arg_id";
        postgres_output value;
    }
--- request eval
["GET /drop", "GET /old", "GET /t?id=1", "GET /drop", "GET /new", "GET /t?id=1", "GET /drop"]
--- response_body eval
["", "", "old", "", "", "new", ""]
--- no_error_log
failed to prepare statement
prepared statement "ngxp



=== TEST 11: two queries that hash alike are still two statements
"Aa" and "BB" come out the same under ngx_hash_key(), 65 * 31 + 97 and
66 * 31 + 66, so these two queries have one hash.  A connection that went
by the hash alone took the second for the first and answered "Aa" to both.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
        postgres_keepalive max=1;
    }
--- config
    location = /aa {
        postgres_pass pg;
        postgres_query ":select 'Aa' where :i:arg_x > 0";
        postgres_output value;
    }

    location = /bb {
        postgres_pass pg;
        postgres_query ":select 'BB' where :i:arg_x > 0";
        postgres_output value;
    }

    location = /count {
        postgres_pass pg;
        postgres_query "select count(*) from pg_prepared_statements";
        postgres_output value;
    }
--- request eval
["GET /aa?x=1", "GET /bb?x=1", "GET /aa?x=1", "GET /bb?x=1", "GET /count"]
--- response_body eval
["Aa", "BB", "Aa", "BB", "2"]
--- no_error_log
failed to prepare statement



=== TEST 12: a query of nothing but a colon and a word reads $sql
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        set $sql "select name from cats where id = :i:arg_id";
        postgres_pass pg;
        postgres_query ":list";
        postgres_output value;
    }
--- request
GET /t?id=3
--- response_body chop
tom



=== TEST 13: ... and answers 500 when there is no $sql
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":list";
        postgres_output value;
    }
--- request
GET /t
--- error_code: 500
--- error_log
postgres: ":list" takes its query from "$sql", which is not set



=== TEST 14: a partial from $meta, with a parameter of its own
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        set $meta "{\"cond\":\"id = :i:arg_id\"}";
        postgres_pass pg;
        postgres_query ":select name from cats where :@:cond";
        postgres_output value;
    }
--- request
GET /t?id=1
--- response_body chop
bob



=== TEST 15: a partial when there is no $meta
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select name from cats where :@:cond";
        postgres_output value;
    }
--- request
GET /t?id=1
--- error_code: 500
--- error_log
postgres: "$meta" is not set, for the partial ":@:cond"



=== TEST 16: a partial that $meta does not have
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        set $meta "{\"cond\":\"id = :i:arg_id\"}";
        postgres_pass pg;
        postgres_query ":select name from cats where :@:other";
        postgres_output value;
    }
--- request
GET /t?id=1
--- error_code: 500
--- error_log
postgres: "$meta" has no partial ":@:other"



=== TEST 17: a variable in a partial is replaced by a longer value
The partial is SQL, and $arg_id in it is text put into it, not a parameter.
The buffer for it used to be as long as the partial as written, so a value
longer than "$arg_id" was written past its end.  $dollar is how a literal
dollar sign gets into $meta: "set" would replace the variable itself.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }

    geo $dollar {
        default "$";
    }
--- config
    location = /t {
        set $meta "{\"cond\":\"id = ${dollar}arg_id\"}";
        postgres_pass pg;
        postgres_query ":select name from cats where :@:cond";
        postgres_output value;
    }
--- request
GET /t?id=0000000000000001
--- response_body chop
bob



=== TEST 18: a partial that names itself
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        set $meta "{\"cond\":\":@:cond\"}";
        postgres_pass pg;
        postgres_query ":select name from cats where :@:cond";
        postgres_output value;
    }
--- request
GET /t
--- error_code: 500
--- error_log
postgres: the partial ":@:cond" is nested more than 8 deep



=== TEST 19: a query with a variable in it that ends in a parameter
A query with a variable in it is put together per request in a buffer of
exactly its length, with nothing after it.  The parser used to look for
the end of a name, and copy the tail, one byte past that.  Only ASan sees
it: the run under the sanitizers is the one this block is for.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        postgres_pass pg;
        postgres_query ":select name from cats where name <> '$arg_not' and id = :i:arg_id";
        postgres_output value;
    }
--- request
GET /t?not=x&id=3
--- response_body chop
tom



=== TEST 20: the same with the query from $sql
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config
    location = /t {
        set $sql "select name from cats where name <> '$arg_not' and id = :i:arg_id";
        postgres_pass pg;
        postgres_query ":list";
        postgres_output value;
    }
--- request
GET /t?not=x&id=1
--- response_body chop
bob



=== TEST 21: thirty parameters, the most one query may have
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config eval
"
    location = /t {
        postgres_pass pg;
        postgres_query \":select num_nonnulls("
    . join(", ", map { ":arg_p$_" } 1 .. 30) . ")\";
        postgres_output value;
    }
"
--- request eval
"GET /t?" . join("&", map { "p$_=x" } 1 .. 30)
--- response_body chop
30



=== TEST 22: thirty-one in the configuration are refused at startup
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config eval
"
    location = /t {
        postgres_pass pg;
        postgres_query \":select num_nonnulls("
    . join(", ", map { ":arg_p$_" } 1 .. 31) . ")\";
        postgres_output value;
    }
"
--- must_die
--- error_log
more than 30 parameters in "postgres_query"



=== TEST 23: thirty-one that only $sql brings are refused per request
The arrays the parameters go into hold thirty, and nothing checked it: the
thirty-first name was written past the end of all three.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
    }
--- config eval
"
    location = /t {
        set \$sql \"select num_nonnulls("
    . join(", ", map { ":arg_p$_" } 1 .. 31) . ")\";
        postgres_pass pg;
        postgres_query \":list\";
        postgres_output value;
    }
"
--- request eval
"GET /t?" . join("&", map { "p$_=x" } 1 .. 31)
--- error_code: 500
--- error_log
postgres: more than 30 parameters in one prepared query



=== TEST 24: select * after the table gained a column is prepared again
A prepared statement keeps the result columns it was planned with, and the
server refuses to run it once a "select *" would give others: "cached plan
must not change result type".  That request used to answer 500, once on
every pooled connection that had prepared the statement.  Now the module
query again, once, in the same
request.  The count says the new statement is then used and not prepared
anew each time: two on the connection after the first round of
repeat_each, the dead one and the new one, and four after the second,
which finds the last one of the first round planned for the wider table.
--- http_config
    upstream pg {
        postgres_server 127.0.0.1:15432 dbname=ngxtest user=postgres;
        postgres_keepalive max=1;
    }
--- config
    location = /drop {
        postgres_pass pg;
        postgres_query "drop table if exists widen";
        postgres_output none;
    }

    location = /create {
        postgres_pass pg;
        postgres_query "create table widen as select 1 as id, 'a'::text as a";
        postgres_output none;
    }

    location = /alter {
        postgres_pass pg;
        postgres_query "alter table widen add column b text";
        postgres_output none;
    }

    location = /t {
        postgres_pass pg;
        postgres_query ":select * from widen where id = :i:arg_id";
        postgres_output text;
    }

    location = /count {
        postgres_pass pg;
        postgres_query "select count(*) from pg_prepared_statements";
        postgres_output value;
    }
--- request eval
["GET /drop", "GET /create", "GET /t?id=1", "GET /alter", "GET /t?id=1", "GET /t?id=1", "GET /count", "GET /drop"]
--- response_body_like eval
["^\$", "^\$", "^1\na\$", "^\$", "^1\na\n\\(null\\)\$", "^1\na\n\\(null\\)\$", "^[24]\$", "^\$"]
--- no_error_log
failed to receive result
