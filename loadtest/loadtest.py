#!/usr/bin/env python3
"""Нагрузочный тест Cinema Booking.

Только стандартная библиотека Python: запускается в контейнере из образа приложения.
Работает по HTTPS с проверкой сертификата сервера по CA (--cacert) и с аутентификацией:
сначала вход (POST /auth/login, логин и пароль из переменных LT_USER и LT_PASSWORD), дальше токен
передаётся в каждом запросе. Пользователю нужны права movies:read и movies:write (например, admin).
Сценарий: сначала создаётся несколько фильмов (POST /movies), затем N параллельных
соединений в течение заданного времени шлют смесь запросов:
    GET /movies/{id}  - чтение (через кэш Redis),
    POST /movies      - запись (PostgreSQL + событие в RabbitMQ), доля задаётся --write-share.
В отчёте: RPS, доля успешных запросов, коды ответов, задержки (p50/p95/p99),
распределение запросов по репликам (по заголовку X-Served-By) и динамика по времени.
"""
import argparse
import http.client
import json
import math
import os
import random
import ssl
import sys
import threading
import time
from collections import Counter, defaultdict
from urllib.parse import urlparse

TIMEOUT = 10  # секунд на один запрос


def percentile(sorted_values, p):
    if not sorted_values:
        return 0.0
    k = max(0, math.ceil(p / 100 * len(sorted_values)) - 1)
    return sorted_values[k]


def make_conn(target):
    """target = (scheme, host, port, ssl_context, token). Соединение HTTP или HTTPS (с проверкой сертификата)."""
    scheme, host, port, ctx, _ = target
    if scheme == "https":
        return http.client.HTTPSConnection(host, port, timeout=TIMEOUT, context=ctx)
    return http.client.HTTPConnection(host, port, timeout=TIMEOUT)


def request(conn, method, path, body=None, token=None):
    headers = {"Content-Type": "application/json"} if body is not None else {}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    conn.request(method, path, body=body, headers=headers)
    resp = conn.getresponse()
    data = resp.read()
    return resp.status, resp.getheader("X-Served-By"), data


def login(target, user, password):
    conn = make_conn(target)
    status, _, data = request(conn, "POST", "/auth/login", json.dumps({"username": user, "password": password}))
    conn.close()
    if status != 200:
        sys.exit(f"Вход не удался: HTTP {status}. Проверьте LT_USER/LT_PASSWORD (ADMIN_USER/ADMIN_PASSWORD в .env).")
    return json.loads(data)["access_token"]


def seed_movies(target, count):
    """Создаёт фильмы и возвращает их id (нужны для GET /movies/{id})."""
    conn = make_conn(target)
    token = target[4]
    ids = []
    for n in range(count):
        body = json.dumps({"title": f"Seed {n}", "genre": "Test", "duration_minutes": 90 + n})
        status, _, data = request(conn, "POST", "/movies", body, token)
        if status not in (200, 201):
            sys.exit(f"Не удалось создать тестовый фильм: HTTP {status}. Система запущена? (./run.sh)")
        ids.append(json.loads(data)["id"])
    conn.close()
    return ids


def worker(target, deadline, t0, ids, write_share, results):
    conn = make_conn(target)
    token = target[4]
    rnd = random.Random()
    while True:
        now = time.monotonic()
        if now >= deadline:
            break
        try:
            if rnd.random() < write_share:
                body = json.dumps({"title": f"Load {rnd.randrange(10**9)}", "genre": "Test",
                                   "duration_minutes": rnd.randrange(60, 200)})
                start = time.monotonic()
                status, served_by, _ = request(conn, "POST", "/movies", body, token)
            else:
                start = time.monotonic()
                status, served_by, _ = request(conn, "GET", f"/movies/{rnd.choice(ids)}", None, token)
            results.append((start - t0, time.monotonic() - start, status, served_by))
        except Exception:
            # обрыв соединения, таймаут: фиксируем ошибку и открываем новое соединение
            results.append((now - t0, time.monotonic() - now, "ERR", None))
            conn.close()
            conn = make_conn(target)
    conn.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("url", help="адрес балансировщика, например https://10.10.1.2:8443")
    ap.add_argument("--cacert", default="/certs/ca.crt", help="CA для проверки сертификата сервера (по умолчанию /certs/ca.crt)")
    ap.add_argument("-d", "--duration", type=int, default=30, help="длительность, секунд (по умолчанию 30)")
    ap.add_argument("-c", "--concurrency", type=int, default=50, help="параллельных соединений (по умолчанию 50)")
    ap.add_argument("--write-share", type=float, default=0.1, help="доля запросов POST, 0..1 (по умолчанию 0.1)")
    ap.add_argument("--label", default="", help="метка сценария для заголовка отчёта")
    ap.add_argument("--bucket", type=int, default=5, help="шаг таблицы динамики, секунд (по умолчанию 5)")
    args = ap.parse_args()

    u = urlparse(args.url)
    scheme, host, port = u.scheme, u.hostname, u.port or (443 if u.scheme == "https" else 80)
    ctx = ssl.create_default_context(cafile=args.cacert) if scheme == "https" else None
    user, password = os.environ.get("LT_USER"), os.environ.get("LT_PASSWORD")
    if not (user and password):
        sys.exit("Задайте LT_USER и LT_PASSWORD (loadtest.sh берёт их из .env)")
    token = login((scheme, host, port, ctx, None), user, password)
    target = (scheme, host, port, ctx, token)

    ids = seed_movies(target, 20)
    print(f"Тест: {args.label or '-'} | {args.url} | {args.concurrency} соединений | "
          f"{args.duration} с | доля записи {args.write_share:.0%}", flush=True)

    per_thread = [[] for _ in range(args.concurrency)]
    t0 = time.monotonic()
    deadline = t0 + args.duration
    threads = [threading.Thread(target=worker, args=(target, deadline, t0, ids, args.write_share, per_thread[i]))
               for i in range(args.concurrency)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    elapsed = time.monotonic() - t0

    results = [r for chunk in per_thread for r in chunk]
    total = len(results)
    if total == 0:
        sys.exit("Нет ни одного завершённого запроса")
    ok = sum(1 for r in results if isinstance(r[2], int) and 200 <= r[2] < 300)
    codes = Counter(str(r[2]) for r in results)
    lat = sorted(r[1] * 1000 for r in results if r[2] != "ERR")

    print("\n=== Итоги ===")
    print(f"Запросов всего:      {total}")
    print(f"Пропускная способность: {total / elapsed:.1f} запросов/с")
    print(f"Успешных (2xx):      {ok} ({ok / total:.1%})")
    print("Коды ответов:        " + ", ".join(f"{k}: {v}" for k, v in sorted(codes.items())))
    if lat:
        print("Задержка, мс:        "
              f"min {lat[0]:.1f} | p50 {percentile(lat, 50):.1f} | p90 {percentile(lat, 90):.1f} | "
              f"p95 {percentile(lat, 95):.1f} | p99 {percentile(lat, 99):.1f} | max {lat[-1]:.1f}")

    served = Counter(r[3] for r in results if r[3])
    print("\n=== Распределение по репликам (X-Served-By) ===")
    for name, n in sorted(served.items()):
        print(f"  {name:<24} {n:>8}  {n / sum(served.values()):6.1%}")
    if not served:
        print("  заголовок X-Served-By не получен")

    print(f"\n=== Динамика (шаг {args.bucket} с) ===")
    print(f"{'время, с':>10} {'запросов':>9} {'ошибок':>7} {'p95, мс':>9}")
    buckets = defaultdict(list)
    for rel, dur, status, _ in results:
        buckets[int(rel // args.bucket)].append((dur, status))
    for b in sorted(buckets):
        items = buckets[b]
        errs = sum(1 for _, s in items if not (isinstance(s, int) and 200 <= s < 300))
        ls = sorted(d * 1000 for d, s in items if s != "ERR")
        print(f"{b * args.bucket:>4}-{(b + 1) * args.bucket:<5} {len(items):>9} {errs:>7} {percentile(ls, 95):>9.1f}")


if __name__ == "__main__":
    main()
