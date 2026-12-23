#!/usr/bin/env python3
"""Клиент проверок безопасности (ДЗ 7). Только стандартная библиотека; запускается test_security.sh
в контейнере из образа приложения, чтобы клиент имел заданный IP-адрес в Public Zone.

Окружение: BASE (например https://10.10.1.3:8443 — ДЗ 8, вход через WAF), CA (путь к ca.crt),
ADMIN_USER, ADMIN_PASSWORD.
Команды:
  rbac                       полный набор проверок RBAC (создаёт и в конце удаляет тестовых пользователей)
  tls                        проверки TLS (цепочка, отказ без CA, открытый HTTP на TLS-порту)
  probe                      GET /movies без токена: печатает только код ответа (401 = IP допущен, 403 = ACL отказал)
                             PROBE_XFF=<ip> добавляет заголовок X-Forwarded-For (проверка подделки)
  acl-add <allow|deny> <cidr>   добавить правило ACL от имени admin; печатает HTTP-код и id правила
  acl-del <id>               удалить правило ACL
  acl-list                   вывести правила ACL
  raw <method> <path> [UA]   один запрос, печатает только код (проверки WAF, ДЗ 8)
  burst <n> <method> <path>  n запросов подряд в одном процессе: проверка лимита 10 req/min
"""
import http.client
import json
import os
import secrets
import socket
import ssl
import sys
from urllib.parse import urlparse

BASE = os.environ.get("BASE", "https://10.10.1.3:8443")
CA = os.environ.get("CA", "/certs/ca.crt")
ADMIN_USER = os.environ.get("ADMIN_USER", "admin")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")
U = urlparse(BASE)
CTX = ssl.create_default_context(cafile=CA)
CTX.check_hostname = False   # обращаемся по IP; цепочка по CA проверяется (verify_mode=CERT_REQUIRED)

FAILED = 0


def call(method, path, body=None, token=None, headers=None, ctx=CTX):
    conn = http.client.HTTPSConnection(U.hostname, U.port or 443, timeout=10, context=ctx)
    h = dict(headers or {})
    if body is not None:
        h["Content-Type"] = "application/json"
    if token:
        h["Authorization"] = f"Bearer {token}"
    conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
    r = conn.getresponse()
    raw = r.read()
    conn.close()
    try:
        data = json.loads(raw) if raw else None
    except ValueError:
        data = raw.decode(errors="replace")
    return r.status, data


def login(user, password):
    st, d = call("POST", "/auth/login", {"username": user, "password": password})
    return d["access_token"] if st == 200 else None


def check(label, got, expected):
    global FAILED
    ok = got == expected if not isinstance(expected, tuple) else got in expected
    print(f"{'+ OK   ' if ok else '- FAIL '} {label}  (HTTP {got}{'' if ok else f', ожидалось {expected}'})")
    if not ok:
        FAILED += 1


def rbac():
    print("== Аутентификация ==")
    check("запрос без токена отклонён", call("GET", "/movies")[0], 401)
    check("неверный токен отклонён", call("GET", "/movies", token="x" * 40)[0], 401)
    check("неверный пароль администратора", call("POST", "/auth/login", {"username": ADMIN_USER, "password": "wrong-password"})[0], 401)
    check("несуществующий пользователь (тот же ответ 401)", call("POST", "/auth/login", {"username": "no_such_user_zz", "password": "whatever1"})[0], 401)
    admin = login(ADMIN_USER, ADMIN_PASSWORD)
    check("вход администратора", 200 if admin else 0, 200)
    if not admin:
        print("Без входа администратора дальше проверять нечего"); return
    st, me = call("GET", "/auth/me", token=admin)
    check("/auth/me показывает роль admin", 200 if me and me.get("role") == "admin" else st, 200)

    print("\n== Создание пользователей и прав (admin) ==")
    pw = {n: secrets.token_urlsafe(12) for n in ("manager", "viewer", "auditor")}
    uid = {}
    for name in ("manager", "viewer", "auditor"):
        st, d = call("POST", "/users", {"username": f"test_{name}", "password": pw[name], "role": name}, admin)
        if st == 409:   # остался от прошлого запуска: сбрасываем пароль и роль
            users = call("GET", "/users", token=admin)[1]
            old = next(u for u in users if u["username"] == f"test_{name}")
            st, d = call("PATCH", f"/users/{old['id']}", {"password": pw[name], "role": name, "is_active": True}, admin)
            st = 201 if st == 200 else st
        check(f"создан test_{name} с ролью {name}", st, 201)
        uid[name] = d["id"] if isinstance(d, dict) and "id" in d else None
    check("слабый пароль (< 8 символов) отклонён", call("POST", "/users", {"username": "test_weak", "password": "123", "role": "viewer"}, admin)[0], 422)
    check("неизвестная роль отклонена", call("POST", "/users", {"username": "test_x1", "password": "longenough1", "role": "nope"}, admin)[0], 422)
    tok = {n: login(f"test_{n}", pw[n]) for n in pw}

    print("\n== viewer: только чтение фильмов ==")
    check("GET /movies", call("GET", "/movies", token=tok["viewer"])[0], 200)
    check("POST /movies запрещён", call("POST", "/movies", {"title": "X", "genre": "Y", "duration_minutes": 90}, tok["viewer"])[0], 403)
    check("GET /users запрещён", call("GET", "/users", token=tok["viewer"])[0], 403)
    check("POST /users запрещён", call("POST", "/users", {"username": "test_evil", "password": "longenough1", "role": "admin"}, tok["viewer"])[0], 403)
    check("GET /acl запрещён", call("GET", "/acl", token=tok["viewer"])[0], 403)

    print("\n== manager: фильмы читает и создаёт, управлять людьми не может ==")
    st, mv = call("POST", "/movies", {"title": "RBAC test", "genre": "Test", "duration_minutes": 100}, tok["manager"])
    check("POST /movies", st, 201)
    if st == 201:
        check("GET /movies/{id}", call("GET", f"/movies/{mv['id']}", token=tok["manager"])[0], 200)
    check("валидация: длительность -5 отклонена", call("POST", "/movies", {"title": "X", "genre": "Y", "duration_minutes": -5}, tok["manager"])[0], 422)
    check("POST /users запрещён", call("POST", "/users", {"username": "test_evil", "password": "longenough1", "role": "admin"}, tok["manager"])[0], 403)
    check("POST /acl запрещён", call("POST", "/acl", {"action": "deny", "cidr": "10.99.0.0/16"}, tok["manager"])[0], 403)

    print("\n== auditor: читает всё, записать не может ничего ==")
    check("GET /movies", call("GET", "/movies", token=tok["auditor"])[0], 200)
    check("GET /users", call("GET", "/users", token=tok["auditor"])[0], 200)
    check("GET /acl", call("GET", "/acl", token=tok["auditor"])[0], 200)
    check("POST /movies запрещён", call("POST", "/movies", {"title": "X", "genre": "Y", "duration_minutes": 90}, tok["auditor"])[0], 403)
    check("POST /users запрещён", call("POST", "/users", {"username": "test_evil", "password": "longenough1", "role": "admin"}, tok["auditor"])[0], 403)
    check("PATCH /users запрещён", call("PATCH", f"/users/{uid['viewer']}", {"role": "admin"}, tok["auditor"])[0], 403)
    check("POST /acl запрещён", call("POST", "/acl", {"action": "deny", "cidr": "10.99.0.0/16"}, tok["auditor"])[0], 403)

    print("\n== Роли ==")
    check("создана роль report_reader (movies:read)", call("POST", "/roles", {"name": "report_reader", "permissions": ["movies:read"]}, admin)[0], (201, 409))
    check("неизвестное право отклонено", call("POST", "/roles", {"name": "bad_role", "permissions": ["movies:*"]}, admin)[0], 422)
    check("встроенную роль удалить нельзя", call("DELETE", "/roles/admin", token=admin)[0], 409)
    st, d = call("POST", "/users", {"username": "test_custom", "password": secrets.token_urlsafe(12), "role": "report_reader"}, admin)
    check("пользователь с новой ролью создан", st, (201, 409))
    check("роль, назначенную пользователям, удалить нельзя", call("DELETE", "/roles/report_reader", token=admin)[0], 409)

    print("\n== Изменение прав действует сразу ==")
    check("viewer пока не может создавать фильмы", call("POST", "/movies", {"title": "X", "genre": "Y", "duration_minutes": 90}, tok["viewer"])[0], 403)
    check("admin повышает viewer до manager", call("PATCH", f"/users/{uid['viewer']}", {"role": "manager"}, admin)[0], 200)
    check("старый токен viewer отозван", call("GET", "/movies", token=tok["viewer"])[0], 401)
    newtok = login("test_viewer", pw["viewer"])
    check("после повторного входа POST /movies разрешён", call("POST", "/movies", {"title": "X", "genre": "Y", "duration_minutes": 90}, newtok)[0], 201)
    check("admin блокирует пользователя", call("PATCH", f"/users/{uid['viewer']}", {"is_active": False}, admin)[0], 200)
    check("заблокированный не входит", 200 if login("test_viewer", pw["viewer"]) else 401, 401)

    print("\n== Защита от самоблокировки и выход ==")
    admin_id = next(u["id"] for u in call("GET", "/users", token=admin)[1] if u["username"] == ADMIN_USER)
    check("admin не может понизить сам себя", call("PATCH", f"/users/{admin_id}", {"role": "viewer"}, admin)[0], 409)
    check("admin не может удалить сам себя", call("DELETE", f"/users/{admin_id}", token=admin)[0], 409)
    t2 = login(ADMIN_USER, ADMIN_PASSWORD)
    check("logout", call("POST", "/auth/logout", token=t2)[0], 204)
    check("токен после logout недействителен", call("GET", "/auth/me", token=t2)[0], 401)

    print("\n== Защита от перебора паролей ==")
    BF_USER = "test_bf_" + secrets.token_hex(3)
    codes = [call("POST", "/auth/login", {"username": BF_USER, "password": f"guess{i}"})[0] for i in range(7)]
    check("первые 5 попыток: 401", all(c == 401 for c in codes[:5]), True)
    check("после 5 неудач следующая попытка блокируется (429)", codes[5], 429)

    print("\n== Уборка ==")
    for n, i in uid.items():
        if i:
            call("DELETE", f"/users/{i}", token=admin)
    for u in call("GET", "/users", token=admin)[1]:
        if u["username"] == "test_custom":
            call("DELETE", f"/users/{u['id']}", token=admin)
    call("DELETE", "/roles/report_reader", token=admin)
    print("тестовые пользователи и роль удалены")


def tls():
    print("== TLS ==")
    st, _ = call("GET", "/health")
    check("HTTPS с проверкой сертификата по нашему CA работает", st, 200)
    # 1) без нашего CA проверка должна провалиться (сертификат самоподписанной цепочки не в системном хранилище)
    strict = ssl.create_default_context()
    try:
        call("GET", "/health", ctx=strict)
        got = "соединение установлено"
    except ssl.SSLCertVerificationError:
        got = "отказ"
    except ssl.SSLError:
        got = "отказ"
    check("без нашего CA клиент отвергает сертификат", got, "отказ")
    # 2) открытый HTTP на TLS-порту не обслуживается
    try:
        c = http.client.HTTPConnection(U.hostname, U.port or 443, timeout=5)
        c.request("GET", "/health")
        r = c.getresponse(); got = f"ответ {r.status}"
        body = r.read()
        got = "ответ 200" if (r.status == 200 and b"ok" in body) else "не обслужен"
    except Exception:
        got = "не обслужен"
    check("открытый HTTP на TLS-порту не обслуживается", got, "не обслужен")
    # 3) версия протокола и сертификат
    with socket.create_connection((U.hostname, U.port or 443), timeout=5) as s:
        with CTX.wrap_socket(s, server_hostname="cinema.local") as t:
            print(f"  согласованный протокол: {t.version()}, шифр: {t.cipher()[0]}")
            cert = t.getpeercert()
            print(f"  сертификат: {dict(x[0] for x in cert['subject'])['commonName']}, до {cert['notAfter']}, "
                  f"SAN: {', '.join(v for _, v in cert['subjectAltName'])}")
            check("TLS не ниже 1.2", t.version() in ("TLSv1.2", "TLSv1.3"), True)


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "rbac":
        rbac()
    elif cmd == "tls":
        tls()
    elif cmd == "probe":
        h = {"X-Forwarded-For": os.environ["PROBE_XFF"]} if os.environ.get("PROBE_XFF") else None
        print(call("GET", "/movies", headers=h)[0])
        return
    elif cmd == "raw":
        # Проверки WAF: один запрос, на выходе только HTTP-код.
        ua = sys.argv[4] if len(sys.argv) > 4 else None
        h = {"User-Agent": ua} if ua else None
        print(call(sys.argv[2], sys.argv[3], headers=h)[0])
        return
    elif cmd == "burst":
        # Лимит 10 req/min: все запросы в одном процессе, без задержек между docker run.
        n = int(sys.argv[2])
        print(" ".join(str(call(sys.argv[3], sys.argv[4])[0]) for _ in range(n)))
        return
    elif cmd in ("acl-add", "acl-del", "acl-list"):
        admin = login(ADMIN_USER, ADMIN_PASSWORD)
        if not admin:
            print("login failed"); sys.exit(2)
        if cmd == "acl-add":
            st, d = call("POST", "/acl", {"action": sys.argv[2], "cidr": sys.argv[3], "comment": "test_security"}, admin)
            print(st, d.get("id") if isinstance(d, dict) else d)
        elif cmd == "acl-del":
            print(call("DELETE", f"/acl/{sys.argv[2]}", token=admin)[0])
        else:
            print(json.dumps(call("GET", "/acl", token=admin)[1], ensure_ascii=False, indent=2))
        return
    else:
        print(__doc__); sys.exit(2)
    print(f"\nИтог: {'все проверки пройдены' if FAILED == 0 else f'ПРОВАЛЕНО проверок: {FAILED}'}")
    sys.exit(FAILED)


if __name__ == "__main__":
    main()
