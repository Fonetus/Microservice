#!/usr/bin/env python3
"""Сбор журналов контейнеров стенда через Docker Engine API.

Зачем это нужно: Filebeat обычно читает файлы /var/lib/docker/containers с хоста,
но на Docker Desktop (Windows/WSL2) этот путь внутри клиентской среды может
оказаться пустым или указывать на другой Docker daemon. Здесь журналы читаются
через смонтированный docker.sock и складываются в формате json-логов Docker в
общий том, который Filebeat видит как /var/lib/docker/containers.

Только стандартная библиотека Python, образ cinema_booking_app.
"""
import calendar
import http.client
import json
import os
import shutil
import socket
import struct
import sys
import threading
import time
import urllib.parse

SOCK = os.environ.get("DOCKER_SOCK", "/var/run/docker.sock")
OUT = os.environ.get("LOGS_OUT", "/out")
PREFIX = os.environ.get("CONTAINER_PREFIX", "cinema_")
SKIP = {n.strip() for n in os.environ.get("SKIP_CONTAINERS", "cinema_logshipper").split(",") if n.strip()}
API = "/v1.44"
POLL_SECONDS = 2.0

last_ns = {}
state_lock = threading.Lock()


def ts_to_ns(ts):
    """RFC3339Nano -> целые наносекунды от эпохи (для сравнения и since)."""
    try:
        base, frac = ts.rstrip("Z").split(".", 1)
        frac = (frac + "000000000")[:9]
        epoch = calendar.timegm(time.strptime(base, "%Y-%m-%dT%H:%M:%S"))
        return epoch * 1_000_000_000 + int(frac)
    except Exception:
        return int(time.time() * 1_000_000_000)


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, socket_path, timeout=None):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = socket_path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if self.timeout is not None:
            self.sock.settimeout(self.timeout)
        self.sock.connect(self.socket_path)


def api_get(path, timeout=10):
    conn = UnixHTTPConnection(SOCK, timeout=timeout)
    try:
        conn.request("GET", API + path, headers={"Host": "localhost"})
        resp = conn.getresponse()
        body = resp.read()
        if resp.status != 200:
            raise RuntimeError("Docker API %s: HTTP %s %s" % (path, resp.status, body[:200]))
        return body
    finally:
        conn.close()


def list_containers():
    containers = json.loads(api_get("/containers/json"))
    result = []
    for c in containers:
        names = [n.lstrip("/") for n in c.get("Names", [])]
        if not any(n.startswith(PREFIX) for n in names):
            continue
        if any(n in SKIP for n in names):
            continue
        result.append((c["Id"], names[0] if names else c["Id"], int(c.get("Created") or time.time())))
    return result


def emit(out_file, cid, line, stream):
    """line - одна строка лога с префиксом времени Docker (timestamps=1)."""
    if b" " in line:
        ts_raw, msg_raw = line.split(b" ", 1)
        ts = ts_raw.decode("ascii", "replace")
    else:
        ts = time.strftime("%Y-%m-%dT%H:%M:%S.000000000Z", time.gmtime())
        msg_raw = line
    msg = msg_raw.decode("utf-8", "replace")
    if not msg.endswith("\n"):
        msg += "\n"
    ts_ns = ts_to_ns(ts)
    with state_lock:
        # При переподключении since=... может вернуть последние строки повторно.
        if ts_ns <= last_ns.get(cid, -1):
            return
        last_ns[cid] = ts_ns
    record = {"log": msg, "stream": stream, "time": ts}
    out_file.write((json.dumps(record, ensure_ascii=False) + "\n").encode("utf-8"))


def follow(cid, name, since):
    path = "/containers/%s/logs?stdout=1&stderr=1&follow=1&timestamps=1&since=%s" % (
        cid, urllib.parse.quote(str(since))
    )
    conn = UnixHTTPConnection(SOCK, timeout=None)
    try:
        conn.request("GET", API + path, headers={"Host": "localhost"})
        resp = conn.getresponse()
        if resp.status != 200:
            body = resp.read()
            print("logshipper: %s (%s): HTTP %s %s" % (name, cid[:12], resp.status, body[:200]), file=sys.stderr, flush=True)
            return
        out_dir = os.path.join(OUT, cid)
        os.makedirs(out_dir, exist_ok=True)
        out_path = os.path.join(out_dir, cid + "-json.log")
        pending = b""
        buffers = {1: b"", 2: b""}
        with open(out_path, "ab", buffering=0) as out_file:
            while True:
                # read1 отдаёт уже доступные байты, не дожидаясь заполнения всего буфера:
                # иначе контейнеры с редкими/короткими журналами (haproxy, redis, postgres)
                # не попадали бы в файл до накопления 8 КБ.
                chunk = resp.read1(8192) if hasattr(resp, "read1") else resp.read(8192)
                if not chunk:
                    break
                pending += chunk
                while len(pending) >= 8:
                    stream_type = pending[0]
                    if stream_type not in (0, 1, 2) or pending[1:4] != b"\x00\x00\x00":
                        # На всякий случай: контейнер с TTY отдаёт поток без 8-байтовых заголовков.
                        buffers[1] += pending
                        pending = b""
                        break
                    size = struct.unpack(">I", pending[4:8])[0]
                    if len(pending) < 8 + size:
                        break
                    payload = pending[8:8 + size]
                    pending = pending[8 + size:]
                    key = 2 if stream_type == 2 else 1
                    buffers[key] += payload
                    while b"\n" in buffers[key]:
                        line, buffers[key] = buffers[key].split(b"\n", 1)
                        emit(out_file, cid, line + b"\n", "stderr" if key == 2 else "stdout")
            for key, stream in ((1, "stdout"), (2, "stderr")):
                if buffers[key]:
                    emit(out_file, cid, buffers[key], stream)
    except Exception as exc:
        print("logshipper: %s (%s): %s" % (name, cid[:12], exc), file=sys.stderr, flush=True)
    finally:
        conn.close()


def main():
    os.makedirs(OUT, exist_ok=True)
    for entry in os.listdir(OUT):
        target = os.path.join(OUT, entry)
        try:
            if os.path.isdir(target):
                shutil.rmtree(target)
            else:
                os.remove(target)
        except OSError:
            pass
    with open(os.path.join(OUT, ".ready"), "w") as f:
        f.write("ok\n")
    print("logshipper: started, writing to %s" % OUT, flush=True)

    active = {}
    while True:
        try:
            containers = list_containers()
        except Exception as exc:
            print("logshipper: list containers failed: %s" % exc, file=sys.stderr, flush=True)
            time.sleep(POLL_SECONDS)
            continue

        running_ids = set()
        for cid, name, created in containers:
            running_ids.add(cid)
            thread = active.get(cid)
            if thread is not None and thread.is_alive():
                continue
            with state_lock:
                since = last_ns[cid] // 1_000_000_000 if cid in last_ns else created
            thread = threading.Thread(target=follow, args=(cid, name, since), daemon=True)
            active[cid] = thread
            thread.start()

        for cid in list(active):
            if cid not in running_ids and not active[cid].is_alive():
                active.pop(cid, None)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
