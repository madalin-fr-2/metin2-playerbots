#!/usr/bin/env python3
"""Small, WireGuard-only self-registration page for Metin2 accounts."""

from __future__ import annotations

import hashlib
import hmac
import html
import os
import re
import secrets
import threading
import time

import pymysql
from flask import Flask, abort, make_response, redirect, request, session, url_for

app = Flask(__name__)
db_password = os.environ["M2_DB_PASSWORD"]
app.secret_key = os.environ.get("M2_REGISTRATION_SECRET") or hashlib.sha256(
    (db_password + ":metin2-registration").encode("utf-8")
).hexdigest()
app.config.update(
    SESSION_COOKIE_HTTPONLY=True,
    SESSION_COOKIE_SAMESITE="Lax",
    MAX_CONTENT_LENGTH=4096,
)

_rate_lock = threading.Lock()
_attempts: dict[str, list[float]] = {}
_PAGE = """<!doctype html>
<html lang="ro"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Cont nou — Metin2</title>
<style>
body{font:16px system-ui,sans-serif;background:#151923;color:#edf0f6;max-width:34rem;margin:5vh auto;padding:1.2rem}
main{background:#202735;border:1px solid #394457;border-radius:14px;padding:1.5rem}
label{display:block;margin:1rem 0 .35rem}input{box-sizing:border-box;width:100%;padding:.75rem;border-radius:8px;border:1px solid #63708a;background:#111722;color:white}
button{margin-top:1.2rem;padding:.8rem 1.1rem;border:0;border-radius:8px;background:#67c48b;color:#102017;font-weight:700;cursor:pointer}
.note{padding:.8rem;border-radius:8px;background:#29384a}.error{background:#57353b}.hint{color:#c1cada;font-size:.92rem}
</style><main><h1>Creează cont de joc</h1>
<p>Contul și parola sunt alese de tine. Folosește o parolă unică pentru serverul acesta.</p>
{message}
<form method="post" action="/register">
<input type="hidden" name="csrf" value="@@CSRF@@">
<label for="login">Nume cont (4–16 litere/cifre)</label><input id="login" name="login" minlength="4" maxlength="16" pattern="[A-Za-z0-9]+" autocomplete="username" required value="@@LOGIN@@">
<label for="password">Parolă (6–16 caractere ASCII, fără spații)</label><input id="password" name="password" type="password" minlength="6" maxlength="16" autocomplete="new-password" required>
<label for="confirm">Confirmă parola</label><input id="confirm" name="confirm" type="password" minlength="6" maxlength="16" autocomplete="new-password" required>
<label for="delete_code">Cod de ștergere (7 cifre; păstrează-l)</label><input id="delete_code" name="delete_code" inputmode="numeric" pattern="[0-9]{7}" minlength="7" maxlength="7" autocomplete="off" required value="@@DELETE_CODE@@">
<button type="submit">Înregistrează contul</button></form>
<p class="hint">După înregistrare, pornește clientul Metin2 și autentifică-te cu numele și parola alese. Codul de ștergere e necesar pentru operații de cont.</p>
</main></html>"""


def db_connect():
    return pymysql.connect(
        host=os.environ.get("M2_DB_HOST", "mariadb"),
        port=int(os.environ.get("M2_DB_PORT", "3306")),
        user=os.environ["M2_DB_USER"],
        password=db_password,
        charset="latin1",
        autocommit=True,
    )


def m2_hash(password: str) -> str:
    first = hashlib.sha1(password.encode("ascii")).digest()
    return "*" + hashlib.sha1(first).hexdigest().upper()


def render(message: str = "", *, error: bool = False, login: str = "", code: str = ""):
    csrf = session.setdefault("csrf", secrets.token_urlsafe(24))
    note = f'<p class="note{" error" if error else ""}">{html.escape(message)}</p>' if message else ""
    body = _PAGE.replace("{message}", note)
    body = body.replace("@@CSRF@@", html.escape(csrf, quote=True))
    body = body.replace("@@LOGIN@@", html.escape(login, quote=True))
    body = body.replace("@@DELETE_CODE@@", html.escape(code, quote=True))
    response = make_response(body)
    response.headers["Cache-Control"] = "no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Content-Security-Policy"] = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
    return response


def rate_limited(ip: str) -> bool:
    now = time.time()
    with _rate_lock:
        for key in [key for key, values in _attempts.items() if not values or now - values[-1] >= 3600]:
            _attempts.pop(key, None)
        attempts = [stamp for stamp in _attempts.get(ip, []) if now - stamp < 3600]
        if len(attempts) >= 3:
            _attempts[ip] = attempts
            return True
        attempts.append(now)
        _attempts[ip] = attempts
        return False


@app.after_request
def no_cache(response):
    response.headers.setdefault("Cache-Control", "no-store")
    response.headers.setdefault("X-Content-Type-Options", "nosniff")
    response.headers.setdefault("X-Frame-Options", "DENY")
    response.headers.setdefault("Referrer-Policy", "no-referrer")
    response.headers.setdefault("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
    return response


@app.get("/")
def index():
    return redirect(url_for("register"))


@app.route("/register", methods=["GET", "POST"])
def register():
    if request.method == "GET":
        return render()
    ip = request.remote_addr or "unknown"
    if rate_limited(ip):
        return render("Prea multe încercări. Încearcă din nou peste o oră.", error=True), 429
    submitted_csrf = request.form.get("csrf", "")
    expected_csrf = session.get("csrf", "")
    if not expected_csrf or not hmac.compare_digest(submitted_csrf, expected_csrf):
        abort(400)
    login = request.form.get("login", "").strip()
    password = request.form.get("password", "")
    confirm = request.form.get("confirm", "")
    delete_code = request.form.get("delete_code", "").strip()
    if not re.fullmatch(r"[A-Za-z0-9]{4,16}", login):
        return render("Numele contului trebuie să aibă 4–16 litere sau cifre.", error=True, login=login, code=delete_code), 400
    if not re.fullmatch(r"[\x21-\x7e]{6,16}", password):
        return render("Parola trebuie să aibă 6–16 caractere ASCII fără spații.", error=True, login=login, code=delete_code), 400
    if not hmac.compare_digest(password, confirm):
        return render("Parolele nu se potrivesc.", error=True, login=login, code=delete_code), 400
    if not re.fullmatch(r"[0-9]{7}", delete_code):
        return render("Codul de ștergere trebuie să conțină exact 7 cifre.", error=True, login=login, code=delete_code), 400
    try:
        with db_connect() as con, con.cursor() as cur:
            cur.execute(
                "INSERT INTO account.account (login,password,social_id,status) VALUES (%s,%s,%s,'OK')",
                (login, m2_hash(password), delete_code),
            )
    except pymysql.err.IntegrityError:
        return render("Nu am putut crea contul. Verifică numele ales și încearcă altul.", error=True, code=delete_code), 409
    except Exception:
        app.logger.exception("account registration failed")
        return render("Serverul nu a putut crea contul acum. Încearcă mai târziu.", error=True, login=login, code=delete_code), 503
    session.clear()
    return render("Cont creat. Acum pornește Metin2 și autentifică-te cu datele alese.")


@app.get("/health")
def health():
    try:
        with db_connect() as con:
            with con.cursor() as cur:
                cur.execute("SELECT 1")
                cur.fetchone()
    except Exception:
        return "unavailable", 503
    return "ok", 200
