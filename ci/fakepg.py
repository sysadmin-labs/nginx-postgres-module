#!/usr/bin/env python3
#
# Just enough of a PostgreSQL server, on a Unix socket, for ci/reuse.sh to
# end a session in a way that does not depend on the libpq it is run with.
#
# A real server that ends a session sends a FATAL and closes its socket.
# The next write to that socket fails with EPIPE, and whether libpq
# reports that while the query is sent or only at the next read depends on
# the build: the libpq 13 of Rocky Linux 9 does the first, the libpq of the
# GitHub runners the second.  This one sends the same FATAL, shuts its
# writing side, and from then on reads nothing more from that session.
# The client's next write succeeds, whatever the libpq, and nothing that
# happens on this side wakes the client: the end of the stream is waiting
# on its socket, and the module has to find it there.
#
# It answers every simple query with one row and one text column, the
# number it gave the session, as pg_backend_pid() would.  When a file
# called "end" shows up in its directory, it ends the newest session and
# writes that session's number into a file called "ended".
#
# usage: ci/fakepg.py <directory> <port>
#        listens on <directory>/.s.PGSQL.<port> until it is killed

import os
import selectors
import socket
import struct
import sys

directory, port = sys.argv[1], sys.argv[2]
path = os.path.join(directory, ".s.PGSQL." + port)
trigger = os.path.join(directory, "end")
done = os.path.join(directory, "ended")

try:
    os.unlink(path)
except FileNotFoundError:
    pass

listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
listener.bind(path)
listener.listen(16)
listener.setblocking(False)

sel = selectors.DefaultSelector()
sel.register(listener, selectors.EVENT_READ)

sessions = {}       # socket -> {"buf": bytes, "started": bool, "pid": int}
ended = []          # kept open, and never read again
newest = None
next_pid = 4100


def message(kind, payload):
    return kind + struct.pack("!I", len(payload) + 4) + payload


def cstr(text):
    return text.encode() + b"\0"


def error(severity, code, text):
    return message(b"E", b"S" + cstr(severity) + b"V" + cstr(severity) +
                   b"C" + cstr(code) + b"M" + cstr(text) + b"\0")


def ready():
    return message(b"Z", b"I")


def welcome(pid):
    out = message(b"R", struct.pack("!I", 0))
    for name, value in (("server_version", "13.0"),
                        ("server_encoding", "UTF8"),
                        ("client_encoding", "UTF8"),
                        ("DateStyle", "ISO, MDY"),
                        ("integer_datetimes", "on"),
                        ("standard_conforming_strings", "on")):
        out += message(b"S", cstr(name) + cstr(value))
    return out + message(b"K", struct.pack("!II", pid, 0)) + ready()


def answer(pid):
    value = str(pid).encode()
    columns = struct.pack("!H", 1) + cstr("pg_backend_pid") + \
        struct.pack("!IhIhih", 0, 0, 25, -1, -1, 0)
    row = struct.pack("!HI", 1, len(value)) + value
    return (message(b"T", columns) + message(b"D", row) +
            message(b"C", cstr("SELECT 1")) + ready())


def drop(conn):
    sel.unregister(conn)
    conn.close()
    del sessions[conn]


def handle(conn):
    state = sessions[conn]
    try:
        data = conn.recv(65536)
    except OSError:
        data = b""
    if not data:
        drop(conn)
        return
    state["buf"] += data
    while True:
        buf = state["buf"]
        if not state["started"]:
            if len(buf) < 4:
                return
            length = struct.unpack("!I", buf[:4])[0]
            if len(buf) < length:
                return
            state["buf"] = buf[length:]
            state["started"] = True
            conn.sendall(welcome(state["pid"]))
            continue
        if len(buf) < 5:
            return
        kind = buf[:1]
        length = struct.unpack("!I", buf[1:5])[0]
        if len(buf) < 1 + length:
            return
        state["buf"] = buf[1 + length:]
        if kind == b"Q":
            conn.sendall(answer(state["pid"]))
        elif kind == b"X":
            drop(conn)
            return
        else:
            # ci/reuse.sh sends nothing else to this server
            conn.sendall(error("ERROR", "0A000", "not supported here") +
                         ready())


while True:
    for key, _ in sel.select(timeout=0.05):
        if key.fileobj is listener:
            try:
                conn, _ = listener.accept()
            except BlockingIOError:
                continue
            next_pid += 1
            sessions[conn] = {"buf": b"", "started": False, "pid": next_pid}
            sel.register(conn, selectors.EVENT_READ)
            newest = conn
        elif key.fileobj in sessions:
            handle(key.fileobj)

    if os.path.exists(trigger) and newest in sessions:
        conn, pid = newest, sessions[newest]["pid"]
        os.unlink(trigger)
        conn.sendall(error("FATAL", "57P01",
                           "terminating connection due to administrator "
                           "command"))
        conn.shutdown(socket.SHUT_WR)
        sel.unregister(conn)
        del sessions[conn]
        ended.append(conn)
        newest = None
        with open(done + ".tmp", "w") as out:
            out.write("%d\n" % pid)
        os.rename(done + ".tmp", done)
