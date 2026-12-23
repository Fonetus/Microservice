#!/usr/bin/env python3
"""Экспортер метрик контейнеров для Prometheus через Docker Engine API.

Зачем: cAdvisor v0.55 в контейнере, запущенном из WSL, пытается подключиться
к containerd daemon'а Docker Desktop, но видит containerd WSL, и не находит
контейнеры. Этот экспортер читает /containers/{id}/stats через docker.sock
(тот же путь, что использует logshipper) и отдаёт метрики с привычными именами
и метками cAdvisor: container_memory_working_set_bytes, container_cpu_usage_seconds_total,
container_spec_memory_limit_bytes и container_network_*.
"""
import concurrent.futures
import http.client
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SOCK = os.environ.get("DOCKER_SOCK", "/var/run/docker.sock")
PREFIX = os.environ.get("CONTAINER_PREFIX", "cinema_")
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "8080"))
POLL_SECONDS = float(os.environ.get("POLL_SECONDS", "10"))
API = "/v1.44"


class UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, socket_path, timeout=10):
        super().__init__("localhost", timeout=timeout)
        self.socket_path = socket_path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.socket_path)


def api_get(path, timeout=10):
    conn = UnixHTTPConnection(SOCK, timeout=timeout)
    try:
        conn.request("GET", API + path, headers={"Host": "localhost"})
        resp = conn.getresponse()
        body = resp.read()
        if resp.status != 200:
            raise RuntimeError("Docker API %s: HTTP %s" % (path, resp.status))
        return body
    finally:
        conn.close()


def label_value(value):
    return str(value).replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def fetch_stats(container):
    cid = container["Id"]
    names = [n.lstrip("/") for n in container.get("Names", [])]
    name = names[0] if names else cid[:12]
    image = container.get("Image", "")
    try:
        stats = json.loads(api_get("/containers/%s/stats?stream=false" % cid, timeout=20))
    except Exception as exc:
        print("containerexporter: stats %s (%s): %s" % (name, cid[:12], exc), file=sys.stderr, flush=True)
        return None

    labels = 'id="/docker/%s",image="%s",name="%s"' % (
        label_value(cid), label_value(image), label_value(name)
    )
    cpu_total = stats.get("cpu_stats", {}).get("cpu_usage", {}).get("total_usage", 0) or 0
    mem = stats.get("memory_stats", {}) or {}
    mem_usage = mem.get("usage", 0) or 0
    mem_detail = mem.get("stats", {}) or {}
    inactive_file = mem_detail.get("total_inactive_file", mem_detail.get("inactive_file", 0)) or 0
    working_set = max(mem_usage - inactive_file, 0)
    mem_limit = mem.get("limit", 0) or 0
    networks = stats.get("networks", {}) or {}
    rx_bytes = sum((n.get("rx_bytes", 0) or 0) for n in networks.values())
    tx_bytes = sum((n.get("tx_bytes", 0) or 0) for n in networks.values())

    return {
        "labels": labels,
        "container_cpu_usage_seconds_total": cpu_total / 1e9,
        "container_memory_usage_bytes": mem_usage,
        "container_memory_working_set_bytes": working_set,
        "container_spec_memory_limit_bytes": mem_limit,
        "container_network_receive_bytes_total": rx_bytes,
        "container_network_transmit_bytes_total": tx_bytes,
    }


def collect_once():
    containers = json.loads(api_get("/containers/json?all=0"))
    selected = []
    for c in containers:
        names = [n.lstrip("/") for n in c.get("Names", [])]
        if any(n.startswith(PREFIX) for n in names):
            selected.append(c)
    results = []
    if selected:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(16, len(selected))) as pool:
            for item in pool.map(fetch_stats, selected):
                if item is not None:
                    results.append(item)
    return results


METRIC_HELP = {
    "container_cpu_usage_seconds_total": ("counter", "Cumulative CPU time consumed by the container in seconds."),
    "container_memory_usage_bytes": ("gauge", "Current memory usage in bytes."),
    "container_memory_working_set_bytes": ("gauge", "Current working set in bytes."),
    "container_spec_memory_limit_bytes": ("gauge", "Memory limit for the container."),
    "container_network_receive_bytes_total": ("counter", "Cumulative network bytes received."),
    "container_network_transmit_bytes_total": ("counter", "Cumulative network bytes transmitted."),
}


def render_metrics(items):
    lines = []
    for metric, (mtype, help_text) in METRIC_HELP.items():
        lines.append("# HELP %s %s" % (metric, help_text))
        lines.append("# TYPE %s %s" % (metric, mtype))
        for item in items:
            lines.append("%s{%s} %s" % (metric, item["labels"], item[metric]))
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.split("?", 1)[0] in ("/metrics", "/"):
            with CACHE_LOCK:
                body = CACHE_TEXT[0].encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif self.path.split("?", 1)[0] in ("/healthz", "/-/healthy"):
            body = b"ok\n"
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

    def log_message(self, fmt, *args):
        pass


CACHE_LOCK = threading.Lock()
CACHE_TEXT = [""]


def collector_loop():
    while True:
        try:
            items = collect_once()
            text = render_metrics(items)
            with CACHE_LOCK:
                CACHE_TEXT[0] = text
        except Exception as exc:
            print("containerexporter: collect failed: %s" % exc, file=sys.stderr, flush=True)
        time.sleep(POLL_SECONDS)


def main():
    print("containerexporter: listening on :%d" % LISTEN_PORT, flush=True)
    threading.Thread(target=collector_loop, daemon=True).start()
    server = ThreadingHTTPServer(("0.0.0.0", LISTEN_PORT), Handler)
    server.serve_forever()


if __name__ == "__main__":
    main()
