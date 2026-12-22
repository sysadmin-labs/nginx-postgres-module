/*
 * Copyright (c) 2010, FRiCKLE Piotr Sikora <info@frickle.com>
 * Copyright (c) 2009-2010, Xiaozhe Wang <chaoslawful@gmail.com>
 * Copyright (c) 2009-2010, Yichun Zhang <agentzh@gmail.com>
 * All rights reserved.
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 * "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 * LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 * A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 * HOLDERS OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 * SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 * LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 * DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 * THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#ifndef DDEBUG
#define DDEBUG 0
#endif

#include "ngx_postgres_ddebug.h"
#include "ngx_postgres_output.h"
#include "ngx_postgres_processor.h"
#include "ngx_postgres_util.h"
#include "ngx_postgres_variable.h"

#include <stdbool.h>


static ngx_int_t ngx_postgres_upstream_query_sent(ngx_http_request_t *r,
    ngx_connection_t *pgxc, ngx_postgres_upstream_peer_data_t *pgdt,
    int pgrc);


/* After a query has gone out, look at the connection once more in the next
 * step instead of waiting for it to become readable.  What the server sent
 * before the query may already be there: above all the end of the stream
 * from a server that went away while the connection sat in the pool, after
 * the pool's idle handler read what came with it.  epoll reports a socket
 * once when it becomes readable, not again while it stays so, and libpq
 * may take a write to a closed socket for a success and keep the error for
 * the next read: the libpq of the GitHub runners does, the libpq 13 of
 * Rocky Linux 9 does not.  So nothing would wake the request until
 * postgres_result_timeout ran out.  With nothing there yet, the look costs
 * one PQconsumeInput().
 */
static void
ngx_postgres_upstream_look_after_send(ngx_connection_t *pgxc)
{
    ngx_post_event(pgxc->read, &ngx_posted_events);
}


void
ngx_postgres_process_events(ngx_http_request_t *r)
{
    ngx_postgres_upstream_peer_data_t  *pgdt;
    ngx_connection_t                   *pgxc;
    ngx_http_upstream_t                *u;
    ngx_int_t                           rc;

    dd("entering");

    u = r->upstream;
    pgxc = u->peer.connection;
    pgdt = u->peer.data;

    if (!ngx_postgres_upstream_is_my_peer(&u->peer)) {
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: trying to connect to something that"
                      " is not PostgreSQL database");

        goto failed;
    }

    ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "postgres: process events");

    switch (pgdt->state) {
    case state_db_connect:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_connect");
        rc = ngx_postgres_upstream_connect(r, pgxc, pgdt);
        break;
    case state_db_send_query:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_send_query");
        rc = ngx_postgres_upstream_send_query(r, pgxc, pgdt);
        break;
    case state_db_get_prepare:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_get_prepare");
        rc = ngx_postgres_upstream_get_prepare(r, pgxc, pgdt);
        break;
    case state_db_get_result:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_get_result");
        rc = ngx_postgres_upstream_get_result(r, pgxc, pgdt);
        break;
    case state_db_get_ack:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_get_ack");
        rc = ngx_postgres_upstream_get_ack(r, pgxc, pgdt);
        break;
    case state_db_idle:
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "state_db_idle, re-using keepalive connection");
        pgxc->log->action = "sending query to PostgreSQL database";
        pgdt->state = state_db_send_query;
        rc = ngx_postgres_upstream_send_query(r, pgxc, pgdt);
        break;
    default:
        dd("unknown state:%d", pgdt->state);
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: unknown state:%d", pgdt->state);

        goto failed;
    }

    if (rc >= NGX_HTTP_SPECIAL_RESPONSE) {
        ngx_postgres_upstream_finalize_request(r, u, rc);
    } else if (rc == NGX_ERROR) {
        goto failed;
    }

    dd("returning");
    return;

failed:

    ngx_postgres_upstream_next(r, u, NGX_HTTP_UPSTREAM_FT_ERROR);

    dd("returning");
}

ngx_int_t
ngx_postgres_upstream_connect(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    PostgresPollingStatusType  pgrc;

    dd("entering");

    pgrc = PQconnectPoll(pgdt->pgconn);

    ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "postgres: polling while connecting, rc:%d", (int) pgrc);

    if (pgrc == PGRES_POLLING_READING || pgrc == PGRES_POLLING_WRITING) {

        /*
         * Fix for Linux issue found by chaoslawful (via agentzh):
         * "According to the source of libpq (around fe-connect.c:1215), during
         *  the state switch from CONNECTION_STARTED to CONNECTION_MADE, there's
         *  no socket read/write operations (just a plain getsockopt call and a
         *  getsockname call). Therefore, for edge-triggered event model, we
         *  have to call PQconnectPoll one more time (immediately) when we see
         *  CONNECTION_MADE is returned, or we're very likely to wait for a
         *  writable event that has already appeared and will never appear
         *  again :)"
         */
        if (PQstatus(pgdt->pgconn) == CONNECTION_MADE && pgxc->write->ready) {
            dd("re-polling on connection made");

            pgrc = PQconnectPoll(pgdt->pgconn);
            dd("re-polling rc:%d", (int) pgrc);

            ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                           "postgres: re-polling while connecting, rc:%d",
                           (int) pgrc);

            if (pgrc == PGRES_POLLING_READING || pgrc == PGRES_POLLING_WRITING)
            {
                ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                               "postgres: busy while connecting, rc:%d",
                               (int) pgrc);

                dd("returning NGX_AGAIN");
                return NGX_AGAIN;
            }

            goto done;
        }

#if defined(DDEBUG) && (DDEBUG)
        switch (PQstatus(pgdt->pgconn)) {
        case CONNECTION_NEEDED:
             dd("connecting (waiting for connect()))");
             break;
        case CONNECTION_STARTED:
             dd("connecting (waiting for connection to be made)");
             break;
        case CONNECTION_MADE:
             dd("connecting (connection established)");
             break;
        case CONNECTION_AWAITING_RESPONSE:
             dd("connecting (credentials sent, waiting for response)");
             break;
        case CONNECTION_AUTH_OK:
             dd("connecting (authenticated)");
             break;
        case CONNECTION_SETENV:
             dd("connecting (negotiating envinroment)");
             break;
        case CONNECTION_SSL_STARTUP:
             dd("connecting (negotiating SSL)");
             break;
        default:
             /*
              * This cannot happen, PQconnectPoll would return
              * PGRES_POLLING_FAILED in that case.
              */
             dd("connecting (unknown state:%d)", (int) PQstatus(pgdt->pgconn));

             dd("returning NGX_ERROR");
             return NGX_ERROR;
        }
#endif /* DDEBUG */

        ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                       "postgres: busy while connecting, rc:%d", (int) pgrc);

        dd("returning NGX_AGAIN");
        return NGX_AGAIN;
    }

done:

    /* remove connection timeout from new connection */
    if (pgxc->write->timer_set) {
        ngx_del_timer(pgxc->write);
    }

    if (pgrc != PGRES_POLLING_OK) {
        dd("connection failed");
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: connection failed: %s",
                      PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    dd("connected successfully");
    ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "postgres: connected successfully");

    pgxc->log->action = "sending query to PostgreSQL database";
    pgdt->state = state_db_send_query;

    dd("returning");
    return ngx_postgres_upstream_send_query(r, pgxc, pgdt);
}


int generate_prepared_query(ngx_http_request_t *r, char *query, u_char *data,
    int len, int *paramnum, Oid *types, char **values, char **names);


bool is_variable_character(char *p) {
    return ((*p >= '0' && *p <= '9') ||
            (*p >= 'a' && *p <= 'z') ||
            (*p >= 'A' && *p <= 'Z') || *p == '_');
}
/* How deep partials may name further partials.  One that names itself
 * would otherwise recurse until the stack runs out.
 */
#define NGX_POSTGRES_MAX_PARTIAL_DEPTH  8


typedef struct {
    ngx_str_t   key;
    ngx_str_t   text;
} ngx_postgres_partial_t;


/* Put a partial together from its value in $meta, v up to e: a "$name" in
 * it is replaced by the value of that variable, as it stands, and "\u000A"
 * by a newline; the backslash of any other "\u" is dropped.  Both passes
 * are bounded by the buffer the first one measured, so a variable whose
 * value changes in between cannot write past it.
 */
static ngx_int_t
ngx_postgres_partial_expand(ngx_http_request_t *r, u_char *v, u_char *e,
    ngx_str_t *out)
{
    ngx_http_variable_value_t  *vv;
    ngx_str_t                   name;
    u_char                     *c, *z, *buf;
    size_t                      n, size;
    ngx_uint_t                  pass;

    buf = NULL;
    size = 0;
    n = 0;

    for (pass = 0; pass < 2; pass++) {
        n = 0;

        for (c = v; c < e; /* void */) {
            if (*c == '$') {
                for (z = c + 1; z < e && is_variable_character((char *) z); z++) {
                    /* void */
                }

                name.data = c + 1;
                name.len = z - (c + 1);
                c = z;

                if (name.len == 0) {
                    continue;
                }

                vv = ngx_http_get_variable(r, &name,
                                           ngx_hash_key(name.data, name.len));
                if (vv == NULL) {
                    return NGX_ERROR;
                }

                if (vv->not_found || vv->len == 0) {
                    continue;
                }

                if (buf) {
                    if (n + vv->len > size) {
                        return NGX_ERROR;
                    }
                    ngx_memcpy(buf + n, vv->data, vv->len);
                }

                n += vv->len;
                continue;
            }

            if (*c == '\\' && e - c > 1 && c[1] == 'u') {
                if (e - c > 5 && c[2] == '0' && c[3] == '0' && c[4] == '0'
                    && c[5] == 'A')
                {
                    if (buf) {
                        if (n + 1 > size) {
                            return NGX_ERROR;
                        }
                        buf[n] = '\n';
                    }
                    n++;
                    c += 6;

                } else {
                    c++;
                }

                continue;
            }

            if (buf) {
                if (n + 1 > size) {
                    return NGX_ERROR;
                }
                buf[n] = *c;
            }
            n++;
            c++;
        }

        if (buf == NULL) {
            size = n;

            /* one byte more, the parser after this may look at it */
            buf = ngx_pnalloc(r->pool, size + 1);
            if (buf == NULL) {
                return NGX_ERROR;
            }
        }
    }

    buf[n] = '\0';

    out->data = buf;
    out->len = n;

    return NGX_OK;
}


/* Look up the partial ":@:key" in $meta, which holds a JSON object written
 * {"key":"value",...}, with no space around the colon.  The value is SQL:
 * generate_prepared_query() reads it like the rest of the query, :name
 * parameters included.  NGX_DECLINED and a line in the log when $meta or
 * the key is not there.  The key is made of letters, digits and "_" only,
 * which is what makes it safe to log.
 *
 * A partial is put together once per request and remembered, so that the
 * two passes of generate_prepared_query() see the same text.
 */
static ngx_int_t
ngx_postgres_partial(ngx_http_request_t *r, u_char *key, size_t klen,
    ngx_str_t *out)
{
    static ngx_str_t             meta_name = ngx_string("meta");
    ngx_http_variable_value_t   *meta;
    ngx_postgres_ctx_t          *pgctx;
    ngx_postgres_partial_t      *part;
    ngx_uint_t                   i;
    u_char                      *m, *j, *end;
    int                          show;

    show = (int) ngx_min(klen, 64);

    pgctx = ngx_http_get_module_ctx(r, ngx_postgres_module);

    if (pgctx->partials) {
        part = pgctx->partials->elts;
        for (i = 0; i < pgctx->partials->nelts; i++) {
            if (part[i].key.len == klen
                && ngx_strncmp(part[i].key.data, key, klen) == 0)
            {
                *out = part[i].text;
                return NGX_OK;
            }
        }

    } else {
        pgctx->partials = ngx_array_create(r->pool, 2,
                                           sizeof(ngx_postgres_partial_t));
        if (pgctx->partials == NULL) {
            return NGX_ERROR;
        }
    }

    meta = ngx_http_get_variable(r, &meta_name,
                                 ngx_hash_key(meta_name.data, meta_name.len));
    if (meta == NULL) {
        return NGX_ERROR;
    }

    if (meta->not_found || meta->len == 0) {
        ngx_log_error(NGX_LOG_ERR, r->connection->log, 0,
                      "postgres: \"$meta\" is not set, for the partial"
                      " \":@:%*s\"", show, key);
        return NGX_DECLINED;
    }

    end = meta->data + meta->len;

    for (m = meta->data; m < end; m++) {
        if (*m != '"' || (size_t) (end - m) < klen + 4) {
            continue;
        }

        if (ngx_strncmp(m + 1, key, klen) != 0 || m[klen + 1] != '"'
            || m[klen + 2] != ':' || m[klen + 3] != '"')
        {
            continue;
        }

        for (j = m + klen + 4; j < end && *j != '"'; j++) {
            if (*j == '\\' && j + 1 < end) {
                j++;
            }
        }

        if (j == end) {
            break;
        }

        part = ngx_array_push(pgctx->partials);
        if (part == NULL) {
            return NGX_ERROR;
        }

        part->key.data = key;
        part->key.len = klen;

        if (ngx_postgres_partial_expand(r, m + klen + 4, j, &part->text)
            != NGX_OK)
        {
            pgctx->partials->nelts--;
            return NGX_ERROR;
        }

        *out = part->text;
        return NGX_OK;
    }

    ngx_log_error(NGX_LOG_ERR, r->connection->log, 0,
                  "postgres: \"$meta\" has no partial \":@:%*s\"", show, key);

    return NGX_DECLINED;
}


/* A partial in either pass of generate_prepared_query(): look it up, keep
 * count of how deep this is, and hand back what it comes to, or -1.
 */
static int
ngx_postgres_partial_generate(ngx_http_request_t *r, char *query, u_char *key,
    size_t klen, int *paramnum, Oid *types, char **values, char **names)
{
    ngx_postgres_ctx_t  *pgctx;
    ngx_str_t            sub;
    int                  rc;

    pgctx = ngx_http_get_module_ctx(r, ngx_postgres_module);

    if (pgctx->partial_depth == NGX_POSTGRES_MAX_PARTIAL_DEPTH) {
        ngx_log_error(NGX_LOG_ERR, r->connection->log, 0,
                      "postgres: the partial \":@:%*s\" is nested more than"
                      " %d deep", (int) ngx_min(klen, 64), key,
                      NGX_POSTGRES_MAX_PARTIAL_DEPTH);
        return -1;
    }

    if (ngx_postgres_partial(r, key, klen, &sub) != NGX_OK) {
        return -1;
    }

    pgctx->partial_depth++;
    rc = generate_prepared_query(r, query, sub.data, sub.len, paramnum,
                                 types, values, names);
    pgctx->partial_depth--;

    return rc;
}

/* A parameter name as generate_prepared_query() remembers it, ":name" from
 * p up to f, copied and with a NUL after it: the name is compared against
 * later ones by strncmp(), and the query it was found in has no NUL at its
 * end.
 */
static char *
ngx_postgres_param_name(ngx_http_request_t *r, u_char *p, u_char *f)
{
    char  *name;

    name = ngx_pnalloc(r->pool, f - p + 1);
    if (name == NULL) {
        return NULL;
    }

    ngx_memcpy(name, p, f - p);
    name[f - p] = '\0';

    return name;
}


static void
ngx_postgres_too_many_params(ngx_http_request_t *r)
{
    ngx_log_error(NGX_LOG_ERR, r->connection->log, 0,
                  "postgres: more than %d parameters in one prepared query",
                  NGX_POSTGRES_MAX_PARAMS);
}


/* Count the different parameter names a prepared query has, as the first
 * pass of generate_prepared_query() would, for the check at configuration
 * time.  What partials bring in is known only per request and not counted
 * here; generate_prepared_query() checks that.  Stops counting one past
 * the limit.
 */
ngx_uint_t
ngx_postgres_count_params(u_char *data, size_t len)
{
    u_char      *p, *f, *end, *names[NGX_POSTGRES_MAX_PARAMS];
    size_t       lens[NGX_POSTGRES_MAX_PARAMS];
    ngx_uint_t   n, i;

#define AT(q)  ((q) < end ? *(q) : '\0')

    end = data + len;
    n = 0;

    for (p = data; p < end; p++) {
        if (*p != ':') {
            continue;
        }

        if (!((p + 1 < end && is_variable_character((char *) (p + 1)))
              || AT(p + 1) == ':' || AT(p + 1) == '@'))
        {
            continue;
        }

        if (AT(p + 1) == ':') {
            p++;
            continue;
        }

        if (AT(p + 1) == '@' && AT(p + 2) == ':') {
            p += 2;
            continue;
        }

        if (AT(p + 2) == ':') {
            p += 2;
        }

        for (f = p + 1; f < end && is_variable_character((char *) f); f++) {
            /* void */
        }

        for (i = 0; i < n; i++) {
            if (lens[i] == (size_t) (f - p)
                && ngx_memcmp(names[i], p, f - p) == 0)
            {
                break;
            }
        }

        if (i == n) {
            if (n == NGX_POSTGRES_MAX_PARAMS) {
                return n + 1;
            }

            names[n] = p;
            lens[n] = f - p;
            n++;
        }
    }

#undef AT

    return n;
}


/* Returns the length of the query, or -1 when a partial is missing or
 * there are too many parameters; the reason is in the log then.
 */
int generate_prepared_query(ngx_http_request_t *r, char *query, u_char *data, int len, int *paramnum, Oid *types, char **values, char **names) {
    /* Nothing here may look past data + len.  A query with a variable in
     * it, and $sql, are not followed by a NUL or by anything else of ours,
     * so a byte past the end belongs to whatever comes after them in the
     * pool.  AT() is the byte at q, or a NUL past the end.
     */
#define AT(q)  ((q) < end ? *(q) : '\0')

    // compute size for placeholders
    u_char *p = data;
    u_char *end = data + len;
    int size = len;
    if (query == NULL) {
        for (; p < data + len; p++) {
            if (*p == ':' && ((p + 1 < end && is_variable_character((char*)(p + 1))) || AT(p + 1) == ':' || AT(p + 1) == '@')) {
                // leave double colon as is
                if (AT(p + 1) == ':') {
                    p++;
                // :@:query denotes subquery partial
                } else if (AT(p + 2) == ':' && AT(p + 1) == '@') {
                    size -= 2; // :t
                    p += 2;

                    u_char *f = p + 1;
                    while (f < end && is_variable_character((char*)f))
                        f++;
                    size -= f - p - 1; // :name

                    int newsize = ngx_postgres_partial_generate(r, NULL, p + 1, f - p - 1, paramnum, types, values, names);
                    if (newsize < 0) {
                        return -1;
                    }
                    size += newsize; // expanded :sql
                } else {
                    // typed param
                    if (AT(p + 2) == ':') {
                        size -= 2; // :t
                        p += 2;
                    }
                    u_char *f = p + 1;
                    while (f < end && is_variable_character((char*)f))
                        f++;
                    size -= f - p; // :name

                    int i = 0;
                    for (; i < *paramnum; i++) {
                        if (strncmp(names[i], (char *) p, f - p) == 0
                        && !is_variable_character(names[i] + (f - p))) {
                            break;
                        }
                    }
                    if (i == *paramnum) {
                        if (*paramnum == NGX_POSTGRES_MAX_PARAMS) {
                            ngx_postgres_too_many_params(r);
                            return -1;
                        }
                        names[*paramnum] = ngx_postgres_param_name(r, p, f);
                        if (names[*paramnum] == NULL) {
                            return -1;
                        }
                        (*paramnum)++;
                    }
                    char placeholder_name[16];
                    sprintf(placeholder_name, "$%d", i + 1);
                    size += strlen(placeholder_name); // $1


                }

            }
        }
        //fprintf(stdout, "Final query size: [%d]\n", size);
    } else {
        u_char *lastcut = data;
        int counter = 0;
        for (; p < data + len; p++) {
            if (*p == ':' && ((p + 1 < end && is_variable_character((char*)(p + 1))) || AT(p + 1) == ':' || AT(p + 1) == '@')) {
                if (AT(p + 1) == ':') {
                    p++;
                    continue;
                }


                // copy left side
                memcpy(query + counter, lastcut, p - lastcut);
                counter += p - lastcut;

                // partial
                if (AT(p + 2) == ':' && AT(p + 1) == '@') {
                    p += 2;

                    u_char *f = p + 1;
                    while (f < end && is_variable_character((char*)f))
                        f++;

                    // copy middle side
                    int sublen = ngx_postgres_partial_generate(r, query + counter, p + 1, f - p - 1, paramnum, types, values, names);
                    if (sublen < 0) {
                        return -1;
                    }
                    counter += sublen;


                    //fprintf(stdout, "Query after subquery %s\n", query);
                    lastcut = f;
                    //fprintf(stdout, "Final TO RUN :%s %d\n", query, strlen(subquery));

                // typed param
                } else {
                    int type = 0;
                    if (AT(p + 2) == ':') {
                        switch (*(p + 1)) {
                            case 't': case 's':
                                type = 25;
                                break;
                            case 'd': case 'i': case 'n':
                                type = 23;
                                break;
                            case 'f':
                                type = 701;
                                break;
                            case 'b':
                                type = 16;
                                break;
                            case 'j':
                                type = 114;
                                break;
                            default:
                                type = 0;
                        }
                        p += 2;
                    } else { // default is string
                        type = 25;
                    }

                    u_char *f = p + 1;
                    while (f < end && is_variable_character((char*)f))
                        f++;


                    int i = 0;
                    for (; i < *paramnum; i++) {
                        if (strncmp(names[i], (char *) p, f - p) == 0
                        && !is_variable_character(names[i] + (f - p))) {
                            break;
                        }
                    }
                    if (i == *paramnum) {
                        if (*paramnum == NGX_POSTGRES_MAX_PARAMS) {
                            ngx_postgres_too_many_params(r);
                            return -1;
                        }

                        ngx_str_t param_variable;
                        param_variable.data = p + 1;
                        param_variable.len = f - (p + 1);

                        //fprintf(stdout, "req param by name: [%s] %d\n", param_variable.data, param_variable.len);
                        ngx_uint_t param_hash = ngx_hash_key(param_variable.data, param_variable.len);
                        ngx_http_variable_value_t *param_value = ngx_http_get_variable( r, &param_variable, param_hash  );

                        if (param_value != NULL && !param_value->not_found) {
                            char *final_value = ngx_palloc(r->pool, (param_value->len) + 1);
                            if (final_value == NULL) {
                                return -1;
                            }
                            strncpy(final_value, (char *) param_value->data, param_value->len);
                            strncpy(final_value + (param_value->len), "\0", 1);
                            values[*paramnum] = final_value;
                        } else {
                            values[*paramnum] = NULL;
                        }
                        names[*paramnum] = ngx_postgres_param_name(r, p, f);
                        if (names[*paramnum] == NULL) {
                            return -1;
                        }
                        types[*paramnum] = type;
                        (*paramnum)++;
                    }


                    // add placeholder
                    char placeholder_name[16];
                    sprintf(placeholder_name, "$%d", i + 1);
                    memcpy(query + counter, placeholder_name, strlen(placeholder_name));
                    counter += strlen(placeholder_name);

                    lastcut = f;

                    //fprintf(stdout, "Query after param %d %s\n", counter, query);

                // untyped subquery
                }
            }
        }
        memcpy(query + counter, lastcut, data + len - lastcut);
        counter += data + len - lastcut;
        memcpy(query + counter, "\0", 1);
        //fprintf(stdout, "Final query: [%d/%d/%d] [%lu] %s\n", strlen(query), size, counter, strlen(query), query);
        return counter;
    }
    //fprintf(stdout, "Paramnum is %d\n", paramnum);
    return size;

#undef AT
}

/* Turn a query that starts with a colon into the text, types and values of
 * a prepared statement.  This runs from the peer's init, once per request
 * and before any connection is asked for, so that a query that cannot be
 * built ends the request with a 500 from there; later, inside the
 * connection code, there is no clean way to do that.
 */
ngx_int_t
ngx_postgres_upstream_build_prepared(ngx_http_request_t *r,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    static ngx_str_t            action_name = ngx_string("action");
    static ngx_str_t            sql_name = ngx_string("sql");
    ngx_http_variable_value_t  *vv;
    Oid                        *Types;
    const char                **Values;
    const char                 *Names[NGX_POSTGRES_MAX_PARAMS];
    u_char                     *start, *query;
    int                         len, i, paramnum, size;

    Types = ngx_palloc(r->pool, NGX_POSTGRES_MAX_PARAMS * sizeof(Oid));
    Values = ngx_palloc(r->pool,
                        NGX_POSTGRES_MAX_PARAMS * sizeof(const char *));
    if (Types == NULL || Values == NULL) {
        return NGX_ERROR;
    }

    start = pgdt->query.data + 1;
    len = pgdt->query.len - 1;

    /* A colon and a lowercase word and nothing else, ":list", puts the
     * word into $action and takes the query from $sql.
     */
    for (i = 0; i < len && start[i] >= 'a' && start[i] <= 'z'; i++) {
        /* void */
    }

    if (len > 0 && i == len) {
        vv = ngx_http_get_variable(r, &action_name,
                                   ngx_hash_key(action_name.data,
                                                action_name.len));
        if (vv == NULL) {
            return NGX_ERROR;
        }

        vv->data = start;
        vv->len = len;
        vv->valid = 1;
        vv->not_found = 0;

        vv = ngx_http_get_variable(r, &sql_name,
                                   ngx_hash_key(sql_name.data, sql_name.len));
        if (vv == NULL) {
            return NGX_ERROR;
        }

        if (vv->not_found || vv->len == 0) {
            ngx_log_error(NGX_LOG_ERR, r->connection->log, 0,
                          "postgres: \":%*s\" takes its query from \"$sql\","
                          " which is not set", ngx_min(len, 64), start);
            return NGX_ERROR;
        }

        start = vv->data;
        len = vv->len;
    }

    /* measure, then write */
    paramnum = 0;
    size = generate_prepared_query(r, NULL, start, len, &paramnum, NULL, NULL,
                                   (char **) &Names);
    if (size < 0) {
        return NGX_ERROR;
    }

    query = ngx_pnalloc(r->pool, size + 1);
    if (query == NULL) {
        return NGX_ERROR;
    }

    paramnum = 0;
    if (generate_prepared_query(r, (char *) query, start, len, &paramnum,
                                Types, (char **) Values, (char **) &Names)
        < 0)
    {
        return NGX_ERROR;
    }

    pgdt->prepare.query = (char *) query;
    pgdt->prepare.len = ngx_strlen(query);
    pgdt->prepare.hash = ngx_hash_key(query, pgdt->prepare.len);
    pgdt->prepare.types = Types;
    pgdt->prepare.values = Values;
    pgdt->prepare.nparams = paramnum;

    return NGX_OK;
}


ngx_int_t
ngx_postgres_upstream_send_query(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    ngx_postgres_loc_conf_t  *pglcf;
    ngx_int_t                 pgrc;
    u_char                   *query;

    dd("entering");

    pglcf = ngx_http_get_module_loc_conf(r, ngx_postgres_module);



    if (pgdt->prepare.query) {
        Oid         *Types = pgdt->prepare.types;
        const char **Values = pgdt->prepare.values;
        int          paramnum = pgdt->prepare.nparams;

        query = (u_char *) pgdt->prepare.query;

        /* Prepared statements are remembered per connection, by hash, in a
         * table of NGX_POSTGRES_MAX_STATEMENTS entries.  Three things about
         * this used to be wrong.
         *
         * The condition was "if (pgdt->statements)", and statements is an
         * array inside the structure, so it was always true: the other
         * branch -- sending the query with its parameters and preparing
         * nothing -- had never run since it was written.  gcc 12 and later
         * refuse the comparison outright under -Werror=address, which is
         * how this came to light.
         *
         * The table filling up wrote past its end.  The loop below leaves n
         * at NGX_POSTGRES_MAX_STATEMENTS when nothing matched and nothing is
         * free, and the old code then assigned to statements[n] -- one past
         * the last element, on top of whatever the structure keeps there.
         * A connection that saw that many distinct queries was enough.
         *
         * And a failed prepare still had its hash written into the table,
         * after which every later request on that connection asked for a
         * statement the server does not have.
         *
         * The prepare itself used to be PQprepare(), which waits for the
         * server's answer and stopped the whole worker for as long as the
         * server took over it.  It is PQsendPrepare() now, the answer is
         * read by ngx_postgres_upstream_get_prepare() as it arrives, and
         * the query goes into the table only once that answer says the
         * statement is there.
         *
         * An entry used to be the hash and nothing else, and the statement
         * was named after it.  ngx_hash_key() is key * 31 + byte, "Aa" and
         * "BB" give the same value, and so two queries that differed only
         * there were one statement to the connection: the second ran the
         * first.  The hash is a shortcut now and the text decides, and the
         * statement is named after its slot, which no other one on the
         * connection has.
         */
        size_t      query_len = pgdt->prepare.len;
        ngx_uint_t  prepared_hash = pgdt->prepare.hash;
        ngx_uint_t  n, matched = 0;

        for (n = 0;
             n < NGX_POSTGRES_MAX_STATEMENTS && pgdt->statements[n].query.data;
             n++)
        {
            if (!pgdt->statements[n].dead
                && pgdt->statements[n].hash == prepared_hash
                && pgdt->statements[n].query.len == query_len
                && ngx_memcmp(pgdt->statements[n].query.data, query,
                              query_len) == 0)
            {
                matched = 1;
                break;
            }
        }

        if (!matched && n == NGX_POSTGRES_MAX_STATEMENTS) {
            /* No room left: send the query with its parameters instead, and
             * say so once rather than on every request.
             */
            ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                           "postgres: %ui prepared statements on this "
                           "connection, sending this one unprepared",
                           (ngx_uint_t) NGX_POSTGRES_MAX_STATEMENTS);

            pgrc = PQsendQueryParams(pgdt->pgconn, (const char *) query,
                                     paramnum, Types,
                                     (const char **) Values, NULL, NULL, 0);

        } else {
            char  *prepared_name;

            prepared_name = ngx_pnalloc(r->pool,
                                        sizeof("ngxp") + NGX_INT_T_LEN);
            if (prepared_name == NULL) {
                dd("returning NGX_ERROR");
                return NGX_ERROR;
            }

            ngx_sprintf((u_char *) prepared_name, "ngxp%ui%Z", n);

            if (matched) {
                pgdt->prepare.slot = n;
                pgdt->prepare.named = 1;

                pgrc = PQsendQueryPrepared(pgdt->pgconn, prepared_name,
                                           paramnum, (const char **) Values,
                                           NULL, NULL, 0);
                dd("Sent query prepared");

            } else {
                /* Prepare first, and do not wait for it here: the answer
                 * comes back through the event loop like any other.
                 * Whatever the query needs afterwards is kept with the
                 * connection until then.
                 */
                if (!PQsendPrepare(pgdt->pgconn, prepared_name,
                                   (const char *) query, paramnum, Types))
                {
                    ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                                  "postgres: sending prepare failed: %s",
                                  PQerrorMessage(pgdt->pgconn));

                    dd("returning NGX_ERROR");
                    return NGX_ERROR;
                }

                pgdt->prepare.name = prepared_name;
                pgdt->prepare.slot = n;
                pgdt->prepare.ok = 0;
                pgdt->prepare.failed = 0;

                /* the result timeout covers the prepare as well */
                ngx_add_timer(pgxc->read, r->upstream->conf->read_timeout);

                ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                               "postgres: preparing statement \"%s\"",
                               prepared_name);

                pgxc->log->action = "preparing statement on PostgreSQL database";
                pgdt->state = state_db_get_prepare;

                ngx_postgres_upstream_look_after_send(pgxc);

                dd("returning NGX_DONE");
                return NGX_DONE;
            }
        }
    } else {

        //fprintf(stdout, "standart QUERY TO RUN : %s\n", pgdt->query.data);

        query = ngx_pnalloc(r->pool, pgdt->query.len + 1);
        if (query == NULL) {
            dd("returning NGX_ERROR");
            return NGX_ERROR;
        }

        (void) ngx_cpystrn(query, pgdt->query.data, pgdt->query.len + 1);


        dd("sending query: %s", query);
        ngx_log_debug1(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                       "postgres: sending query: \"%s\"", query);

        if (pglcf->output_binary) {
            pgrc = PQsendQueryParams(pgdt->pgconn, (const char *) query,
                                     0, NULL, NULL, NULL, NULL, /* binary */ 1);
        } else {
            pgrc = PQsendQuery(pgdt->pgconn, (const char *) query);
        }
    }

    dd("returning");
    return ngx_postgres_upstream_query_sent(r, pgxc, pgdt, pgrc);
}

ngx_int_t
ngx_postgres_upstream_get_prepare(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    ngx_postgres_prepare_t  *pp;
    PGresult                *res;
    int                      pgrc;

    dd("entering");

    pp = &pgdt->prepare;

    /* remove connection timeout from re-used keepalive connection */
    if (pgxc->write->timer_set) {
        ngx_del_timer(pgxc->write);
    }

    if (!PQconsumeInput(pgdt->pgconn)) {
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: failed to consume input: %s",
                      PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    /* Every result up to the NULL that ends them, and each one only after
     * PQisBusy() has said it is complete: PQgetResult() on a result that
     * has not arrived yet waits for it, which is exactly the wait this
     * state is here to avoid.  What was seen is kept in pp, because the
     * results can arrive in more than one event.
     */
    for ( ;; ) {
        if (PQisBusy(pgdt->pgconn)) {
            ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                           "postgres: busy while preparing statement");

            dd("returning NGX_AGAIN");
            return NGX_AGAIN;
        }

        res = PQgetResult(pgdt->pgconn);
        if (res == NULL) {
            break;
        }

        if (PQresultStatus(res) == PGRES_COMMAND_OK) {
            pp->ok = 1;

        } else {
            ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                          "postgres: failed to prepare statement: %s",
                          PQresultErrorMessage(res));
            pp->failed = 1;
        }

        PQclear(res);
    }

    if (PQstatus(pgdt->pgconn) == CONNECTION_BAD) {
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: connection lost while preparing statement:"
                      " %s", PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    pgxc->log->action = "sending query to PostgreSQL database";

    if (pp->ok && !pp->failed) {
        /* The server has it, so this connection remembers it, in memory
         * that lives as long as the connection does.  A connection without
         * a pool has nowhere to keep it, and is not used further.
         */
        size_t   len = pp->len;
        u_char  *text = NULL;

        if (pgxc->pool) {
            text = ngx_pnalloc(pgxc->pool, len);
        }

        if (text == NULL) {
            dd("returning NGX_ERROR");
            return NGX_ERROR;
        }

        ngx_memcpy(text, pp->query, len);

        pgdt->statements[pp->slot].hash = pp->hash;
        pgdt->statements[pp->slot].query.data = text;
        pgdt->statements[pp->slot].query.len = len;

        pp->named = 1;

        pgrc = PQsendQueryPrepared(pgdt->pgconn, pp->name, pp->nparams,
                                   pp->values, NULL, NULL, 0);
        dd("Sent query prepared");

    } else {
        if (!pp->failed) {
            ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                          "postgres: no answer to preparing statement");
        }

        /* Nothing was remembered, so the next request tries again and this
         * one goes out with its parameters.
         */
        pgrc = PQsendQueryParams(pgdt->pgconn, pp->query, pp->nparams,
                                 pp->types, pp->values, NULL, NULL, 0);
    }

    dd("returning");
    return ngx_postgres_upstream_query_sent(r, pgxc, pgdt, pgrc);
}

static ngx_int_t
ngx_postgres_upstream_query_sent(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt, int pgrc)
{
    dd("entering");

    if (pgrc == 0) {
        dd("sending query failed");
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: sending query failed: %s",
                      PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    /* Set the result timeout, unless a prepare before this query has set
     * it already: postgres_result_timeout is one wait for the request, not
     * a fresh one for each round trip.
     */
    if (!pgxc->read->timer_set) {
        ngx_add_timer(pgxc->read, r->upstream->conf->read_timeout);
    }

    dd("query sent successfully");
    ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "postgres: query sent successfully");

    pgxc->log->action = "waiting for result from PostgreSQL database";
    pgdt->state = state_db_get_result;

    ngx_postgres_upstream_look_after_send(pgxc);

    dd("returning NGX_DONE");
    return NGX_DONE;
}

/* "cached plan must not change result type": the server checks a prepared
 * statement against its tables before it runs it, and refuses one whose
 * result columns would change, after a "select *" table gained or lost a
 * column.  That is SQLSTATE 0A000 from RevalidateCachedQuery(); the two
 * together are this check and nothing else, and neither is translated
 * with lc_messages, as the message is.
 */
static ngx_uint_t
ngx_postgres_stale_plan(PGresult *res)
{
    char  *state, *func;

    state = PQresultErrorField(res, PG_DIAG_SQLSTATE);
    func = PQresultErrorField(res, PG_DIAG_SOURCE_FUNCTION);

    return state != NULL && func != NULL
           && ngx_strcmp(state, "0A000") == 0
           && ngx_strcmp(func, "RevalidateCachedQuery") == 0;
}


ngx_int_t
ngx_postgres_upstream_get_result(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    ExecStatusType   pgrc;
    PGresult        *res;
    ngx_int_t        rc;

    dd("entering");

    /* remove connection timeout from re-used keepalive connection */
    if (pgxc->write->timer_set) {
        ngx_del_timer(pgxc->write);
    }

    if (!PQconsumeInput(pgdt->pgconn)) {
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: failed to consume input: %s",
                      PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    if (PQisBusy(pgdt->pgconn)) {
        ngx_log_debug0(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                       "postgres: busy while receiving result");

        dd("returning NGX_AGAIN");
        return NGX_AGAIN;
    }

    dd("receiving result");

    res = PQgetResult(pgdt->pgconn);
    if (res == NULL) {
        dd("receiving result failed");
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: failed to receive result: %s",
                      PQerrorMessage(pgdt->pgconn));

        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    pgrc = PQresultStatus(res);

    if (pgrc == PGRES_FATAL_ERROR && pgdt->prepare.named
        && !pgdt->prepare.replanned && ngx_postgres_stale_plan(res))
    {
        /* The statement was planned for other columns than the table has
         * now, see ngx_postgres_stale_plan().  Nothing ran.  Set it aside,
         * wait until the server is ready again, and prepare the query
         * anew; the request keeps the one timeout it had.
         */
        ngx_log_error(NGX_LOG_INFO, pgxc->log, 0,
                      "postgres: prepared statement \"ngxp%ui\" no longer"
                      " fits its table, preparing it again",
                      pgdt->prepare.slot);

        PQclear(res);

        pgdt->statements[pgdt->prepare.slot].dead = 1;
        pgdt->prepare.named = 0;
        pgdt->prepare.replan = 1;
        pgdt->prepare.replanned = 1;

        pgxc->log->action = "waiting for ACK from PostgreSQL database";
        pgdt->state = state_db_get_ack;

        return ngx_postgres_upstream_get_ack(r, pgxc, pgdt);
    }

    if ((pgrc != PGRES_COMMAND_OK) && (pgrc != PGRES_TUPLES_OK)) {
        dd("receiving result failed");
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: failed to receive result: %s: %s",
                      PQresStatus(pgrc),
                      PQerrorMessage(pgdt->pgconn));

        PQclear(res);

        dd("returning NGX_HTTP_INTERNAL_SERVER_ERROR");
        return NGX_HTTP_INTERNAL_SERVER_ERROR;
    }

    dd("result received successfully, cols:%d rows:%d",
       PQnfields(res), PQntuples(res));

    ngx_log_debug2(NGX_LOG_DEBUG_HTTP, pgxc->log, 0,
                   "postgres: result received successfully, cols:%d rows:%d",
                   PQnfields(res), PQntuples(res));

    pgxc->log->action = "processing result from PostgreSQL database";
    rc = ngx_postgres_process_response(r, res);

    PQclear(res);

    if (rc != NGX_DONE) {
        dd("returning rc:%d", (int) rc);
        return rc;
    }

    dd("result processed successfully");

    pgxc->log->action = "waiting for ACK from PostgreSQL database";
    pgdt->state = state_db_get_ack;

    dd("returning");
    return ngx_postgres_upstream_get_ack(r, pgxc, pgdt);
}

ngx_int_t
ngx_postgres_process_response(ngx_http_request_t *r, PGresult *res)
{
    ngx_postgres_loc_conf_t      *pglcf;
    ngx_postgres_ctx_t           *pgctx;
    ngx_postgres_rewrite_conf_t  *pgrcf;
    ngx_postgres_variable_t      *pgvar;
    ngx_str_t                    *store;
    char                         *affected;
    size_t                        affected_len;
    ngx_uint_t                    i;
    ngx_int_t                     rc;

    dd("entering");

    pglcf = ngx_http_get_module_loc_conf(r, ngx_postgres_module);
    pgctx = ngx_http_get_module_ctx(r, ngx_postgres_module);

    /* set $postgres_columns */
    pgctx->var_cols = PQnfields(res);

    /* set $postgres_rows */
    pgctx->var_rows = PQntuples(res);

    pgctx->res = res;

    /* set $postgres_affected */
    if (ngx_strncmp(PQcmdStatus(res), "SELECT", sizeof("SELECT") - 1)) {
        affected = PQcmdTuples(res);
        affected_len = ngx_strlen(affected);
        if (affected_len) {
            pgctx->var_affected = ngx_atoi((u_char *) affected, affected_len);
        }
    }

    if (pglcf->rewrites) {
        /* process rewrites */
        pgrcf = pglcf->rewrites->elts;
        for (i = 0; i < pglcf->rewrites->nelts; i++) {
            rc = pgrcf[i].handler(r, &pgrcf[i]);
            if (rc != NGX_DECLINED) {
                if (rc >= NGX_HTTP_SPECIAL_RESPONSE) {
                    dd("returning NGX_DONE, status %d", (int) rc);
                    pgctx->status = rc;
                    pgctx->res = NULL;
                    return NGX_DONE;
                }

                pgctx->status = rc;
                break;
            }
        }
    }

    pgctx->res = NULL;

    if (pglcf->variables) {
        /* set custom variables */
        pgvar = pglcf->variables->elts;
        store = pgctx->variables->elts;

        for (i = 0; i < pglcf->variables->nelts; i++) {
            store[i] = ngx_postgres_variable_set_custom(r, res, &pgvar[i]);
            if ((store[i].len == 0) && (pgvar[i].value.required)) {
                dd("returning NGX_DONE, status NGX_HTTP_INTERNAL_SERVER_ERROR");
                pgctx->status = NGX_HTTP_INTERNAL_SERVER_ERROR;
                return NGX_DONE;
            }
        }
    }

    if (pglcf->output_handler) {
        /* generate output */
        dd("returning");
        return pglcf->output_handler(r, res);
    }

    dd("returning NGX_DONE");
    return NGX_DONE;
}

ngx_int_t
ngx_postgres_upstream_get_ack(ngx_http_request_t *r, ngx_connection_t *pgxc,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    PGresult  *res;

    dd("entering");

    if (!PQconsumeInput(pgdt->pgconn)) {
        dd("returning NGX_ERROR");
        return NGX_ERROR;
    }

    if (PQisBusy(pgdt->pgconn)) {
        dd("returning NGX_AGAIN");
        return NGX_AGAIN;
    }

    /* remove result timeout, unless the query goes out again */
    if (pgxc->read->timer_set && !pgdt->prepare.replan) {
        ngx_del_timer(pgxc->read);
    }

    dd("receiving ACK (ready for next query)");

    res = PQgetResult(pgdt->pgconn);
    if (res != NULL) {
        dd("receiving ACK failed");
        ngx_log_error(NGX_LOG_ERR, pgxc->log, 0,
                      "postgres: receiving ACK failed: multiple queries(?)");

        PQclear(res);

        dd("returning NGX_HTTP_INTERNAL_SERVER_ERROR");
        return NGX_HTTP_INTERNAL_SERVER_ERROR;
    }

    dd("ACK received successfully");

    if (pgdt->prepare.replan) {
        pgdt->prepare.replan = 0;

        pgxc->log->action = "sending query to PostgreSQL database";
        pgdt->state = state_db_send_query;

        return ngx_postgres_upstream_send_query(r, pgxc, pgdt);
    }

    pgxc->log->action = "being idle on PostgreSQL database";
    pgdt->state = state_db_idle;

    dd("returning");
    return ngx_postgres_upstream_done(r, r->upstream, pgdt);
}

ngx_int_t
ngx_postgres_upstream_done(ngx_http_request_t *r, ngx_http_upstream_t *u,
    ngx_postgres_upstream_peer_data_t *pgdt)
{
    ngx_postgres_ctx_t  *pgctx;

    dd("entering");

    /* flag for keepalive */
    u->headers_in.status_n = NGX_HTTP_OK;

    pgctx = ngx_http_get_module_ctx(r, ngx_postgres_module);

    if (pgctx->status >= NGX_HTTP_SPECIAL_RESPONSE) {
        ngx_postgres_upstream_finalize_request(r, u, pgctx->status);
    } else {
        ngx_postgres_upstream_finalize_request(r, u, NGX_OK);
    }

    dd("returning NGX_DONE");
    return NGX_DONE;
}
