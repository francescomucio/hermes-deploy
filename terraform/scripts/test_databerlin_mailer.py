"""databerlin-mailer, run as it is installed: its own process, a real UNIX
socket, and a fake SMTP server in the place of Postfix.

    python3 -m unittest discover -s terraform/scripts
"""

import concurrent.futures
import email
import email.policy
import hashlib
import hmac
import json
import os
import socket
import socketserver
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("databerlin-mailer")
SECRET = "0123456789abcdef" * 4
TO = "someone@example.org"


class FakeSMTP(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), FakeSession)
        self.mails = []  # (sender, recipients, bytes)
        self.rcpt = "250 ok"
        self.data = "250 queued"
        self.delay = 0
        self.drop_on_quit = False


class FakeSession(socketserver.StreamRequestHandler):
    def say(self, line):
        self.wfile.write(line.encode() + b"\r\n")

    def handle(self):
        server, sender, to = self.server, None, []
        self.say("220 fake")
        for raw in self.rfile:
            command = raw.decode().strip()
            verb = command[:4].upper()
            if verb == "MAIL":
                sender = command.split("<", 1)[1].split(">")[0]
                self.say("250 ok")
            elif verb == "RCPT":
                if server.rcpt.startswith("250"):
                    to.append(command.split("<", 1)[1].split(">")[0])
                self.say(server.rcpt)
            elif verb == "DATA":
                self.say("354 go")
                lines = []
                for line in self.rfile:
                    if line == b".\r\n":
                        break
                    lines.append(line[1:] if line.startswith(b".") else line)
                time.sleep(server.delay)
                if server.data.startswith("250"):
                    server.mails.append((sender, to, b"".join(lines)))
                self.say(server.data)
            elif verb == "QUIT":
                if not server.drop_on_quit:
                    self.say("221 bye")
                return
            else:
                self.say("250 ok")


class Case(unittest.TestCase):
    allow = "*\n"
    cap = None

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="mailer")
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        (self.dir / "secret").write_text(SECRET + "\n")
        self.allow_file = self.dir / "allow"
        if self.allow is not None:
            self.allow_file.write_text(self.allow)
        self.socket = str(self.dir / "s")
        self.smtp = FakeSMTP()
        threading.Thread(target=self.smtp.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(self.smtp.server_close)
        self.addCleanup(self.smtp.shutdown)
        self.log = self.dir / "log"
        (self.dir / "maillog").mkdir()
        self.start()

    def environment(self):
        env = {
            "PATH": os.environ["PATH"],
            "CREDENTIALS_DIRECTORY": str(self.dir),
            "STATE_DIRECTORY": str(self.dir),
            "MAILER_ALLOW_FILE": str(self.allow_file),
            "MAILER_SOCKET": self.socket,
            "MAILER_SMTP_PORT": str(self.smtp.server_address[1]),
            "MAILER_LOG_DIR": str(self.dir / "maillog"),
        }
        if self.cap is not None:
            env["MAILER_DAILY_CAP"] = str(self.cap)
        return env

    def start(self):
        with self.log.open("a") as out:
            process = subprocess.Popen([sys.executable, str(SCRIPT)], env=self.environment(), stdout=out, stderr=out)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        for _ in range(200):
            try:
                with socket.socket(socket.AF_UNIX) as probe:
                    probe.connect(self.socket)
                return process
            except OSError:
                time.sleep(0.025)
        self.fail(f"not listening: {self.log.read_text()}")

    def raw(self, request: bytes):
        """Sends bytes, returns (status, body)."""
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(15)
            client.connect(self.socket)
            client.sendall(request)
            reply = b""
            while chunk := client.recv(65536):
                reply += chunk
        head, _, body = reply.partition(b"\r\n\r\n")
        return int(head.split()[1]), body

    def post(self, body=None, *, path="/send", method="POST", secret=SECRET, age=0, signed=None, signed_path=None, http=None, **fields):
        if body is None:
            body = json.dumps(self.mail(**fields)).encode()
        stamp = str(int(time.time()) - age)
        signature = hmac.new(secret.encode(), f"{stamp}.{signed_path or path}.".encode() + (signed or body), hashlib.sha256).hexdigest()
        sent = {"Content-Length": str(len(body)), "X-Timestamp": stamp, "X-Signature": signature, **(http or {})}
        head = "".join(f"{name}: {value}\r\n" for name, value in sent.items() if value is not None)
        return self.raw(f"{method} {path} HTTP/1.1\r\nHost: x\r\n{head}\r\n".encode("latin-1") + body)

    @staticmethod
    def mail(**fields):
        mail = {"id": "id-1", "to": TO, "subject": "3 new jobs", "text": "Hello\nsecret-content", **fields}
        return {name: value for name, value in mail.items() if value is not None}

    def status(self, **kwargs):
        return self.post(**kwargs)[0]


def line(queue, dsn="5.1.1", status="bounced", to=TO, daemon="smtp", said="550 5.1.1 no such user"):
    """A delivery line as Postfix writes it."""
    return (
        f"Dec 30 12:00:00 mail postfix/{daemon}[123]: {queue}: to=<{to}>, relay=mx.example.org[192.0.2.1]:25, "
        f"delay=1.2, delays=0.1/0/0.5/0.6, dsn={dsn}, status={status} (host mx.example.org[192.0.2.1] said: {said} "
        "(in reply to RCPT TO command))\n"
    )


class Delivery(Case):
    def test_a_mail_as_postfix_gets_it(self):
        link = f"<https://databerlin.net/api/alerts/unsubscribe?u=12.{'a' * 64}>"
        mail = self.mail(
            subject="Neue Jobs: Köln " + "x" * 100,
            text="Grüße\n.leading dot\n" + "y" * 2000,
            html="<p>Grüße</p>",
            headers={"List-Unsubscribe": link, "List-Unsubscribe-Post": "List-Unsubscribe=One-Click"},
        )
        status, body = self.post(json.dumps(mail).encode())
        self.assertEqual((status, body), (200, b'{"ok":true}'))
        [(sender, to, data)] = self.smtp.mails
        self.assertEqual((sender, to), ("jobs-alert@databerlin.net", [TO]))
        self.assertIn(f"List-Unsubscribe: {link}\r\n".encode(), data)
        self.assertIn(b"List-Unsubscribe-Post: List-Unsubscribe=One-Click\r\n", data)
        self.assertLessEqual(max(len(line) for line in data.split(b"\r\n")), 998)
        message = email.message_from_bytes(data, policy=email.policy.default)
        self.assertEqual(message["From"], "Data Berlin <jobs-alert@databerlin.net>")
        self.assertEqual(message["To"], TO)
        self.assertEqual(message["Subject"], "Neue Jobs: Köln " + "x" * 100)
        self.assertTrue(message["Message-ID"].endswith("@databerlin.net>"))
        self.assertIn("Grüße\n.leading dot\n" + "y" * 2000, message.get_body(("plain",)).get_content().replace("\r\n", "\n"))
        self.assertIn("<p>Grüße</p>", message.get_body(("html",)).get_content())

    def test_a_lone_surrogate_does_not_stop_the_mail(self):
        self.assertEqual(self.status(text="a \ud800 b", subject="s \udfff"), 200)

    def test_the_socket_is_for_owner_and_group_only(self):
        self.assertEqual(stat.S_IMODE(os.stat(self.socket).st_mode), 0o660)

    def test_it_starts_again_over_its_old_socket(self):
        self.start()
        self.assertEqual(self.status(), 200)


class Auth(Case):
    def assert_refused(self, **kwargs):
        self.assertEqual(self.post(**kwargs), (401, b""))
        self.assertEqual(self.smtp.mails, [])

    def test_wrong_secret(self):
        self.assert_refused(secret="f" * 64)

    def test_too_old_or_from_the_future(self):
        self.assert_refused(age=302)
        self.assert_refused(age=-302)
        self.assertEqual(self.status(age=290), 200)

    def test_changed_body(self):
        body = json.dumps(self.mail()).encode()
        self.assert_refused(body=body.replace(b"someone", b"another"), signed=body)

    def test_missing_or_odd_headers(self):
        for headers in (
            {"X-Signature": None}, {"X-Timestamp": None}, {"X-Signature": "é"},
            {"X-Timestamp": "1.7e9"}, {"X-Timestamp": "²"}, {"X-Timestamp": "-1"},
        ):
            self.assert_refused(http=headers)

    def test_the_json_is_not_read_before_the_signature(self):
        self.assert_refused(body=b"{not json", secret="f" * 64)


class Requests(Case):
    def test_only_post_send(self):
        for method, path in (("GET", "/send"), ("PUT", "/send"), ("HEAD", "/send"), ("POST", "/"), ("POST", "/send?x=1"), ("POST", "/send/")):
            self.assertEqual(self.status(path=path, method=method), 404, f"{method} {path}")
        self.assertEqual(self.smtp.mails, [])

    def test_size_and_length(self):
        # Refused from the header alone: no body is sent at all.
        self.assertEqual(self.raw(b"POST /send HTTP/1.1\r\nContent-Length: 262145\r\n\r\n")[0], 413)
        self.assertEqual(self.raw(b"POST /send HTTP/1.1\r\n\r\n")[0], 411)
        self.assertEqual(self.raw(b"POST /send HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n")[0], 411)
        self.assertEqual(self.raw(b"POST /send HTTP/1.1\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}")[0], 411)
        self.assertEqual(self.raw(b"POST /send HTTP/1.1\r\nContent-Length: -1\r\n\r\n")[0], 400)
        self.assertEqual(self.status(text="z" * 250_000), 200)

    def test_a_body_that_never_comes(self):
        started = time.monotonic()
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(20)
            client.connect(self.socket)
            client.sendall(b"POST /send HTTP/1.1\r\nContent-Length: 100\r\n\r\nabc")
            client.shutdown(socket.SHUT_WR)
            self.assertIn(b" 400 ", client.recv(100))
        self.assertLess(time.monotonic() - started, 5)


class Fields(Case):
    def assert_bad(self, **fields):
        self.assertEqual(self.status(**fields), 400, repr(fields))
        self.assertEqual(self.smtp.mails, [])

    def test_line_breaks_and_controls_in_header_values(self):
        for bad in ("\r\nBcc: x@example.org", "\n", "\r", "\0", "\t", "\x7f", "\x85", "\u2028"):
            self.assert_bad(subject=f"a{bad}b")
            self.assert_bad(headers={"List-Unsubscribe": f"<a>{bad}b"})
            self.assert_bad(headers={"List-Unsubscribe-Post": f"a{bad}b"})
            self.assert_bad(to=f"a{bad}b@example.org")
        self.assert_bad(to="a@example.org\n")
        self.assert_bad(id="abc\n")

    def test_one_bare_address_only(self):
        for to in (
            "a@example.org,b@example.org", "a@example.org b@example.org", "a@example.org;b@example.org",
            "A <a@example.org>", "<a@example.org>", '"a b"@example.org', "a@[127.0.0.1]", "a@localhost",
            "a@@example.org", "@example.org", "a@", "a..b@example.org", "ü@example.org", "a@ex_ample.org",
            "group:a@example.org;", "a(comment)@example.org", "a@example.org" + "x" * 250, "", ["a@example.org"], None,
        ):
            self.assert_bad(to=to)

    def test_the_same_address_rule_as_the_worker(self):
        for to in ("a" * 65 + "@gmx.de", "a@gmx.d", "a@b.c"):
            self.assert_bad(to=to)
        for i, to in enumerate(("a" * 64 + "@gmx.de", "a@gmx.de", "a@b.co")):
            self.assertEqual(self.status(id=f"ok{i}", to=to), 200, to)

    def test_only_the_two_unsubscribe_headers(self):
        for headers in ({"Bcc": "x@example.org"}, {"From": "x@example.org"}, {"list-unsubscribe": "<x>"}, ["x"], {"List-Unsubscribe": "<é>"}, {"List-Unsubscribe": "a" * 901}, {"List-Unsubscribe": 1}):
            self.assert_bad(headers=headers)

    def test_no_other_fields_and_no_other_shapes(self):
        self.assert_bad(cc="x@example.org")
        self.assert_bad(**{"from": "x@databerlin.net"})
        self.assert_bad(id="a" * 65)
        self.assert_bad(id="a b")
        self.assert_bad(subject="")
        self.assert_bad(subject="s" * 501)
        self.assert_bad(text=7)
        self.assert_bad(text="a\0b")
        self.assert_bad(html=["x"])
        for body in (b"", b"[]", b"null", b"{not json", b"\xff", b"[" * 100_000):
            self.assertEqual(self.status(body=body), 400, body[:10])


class Repeats(Case):
    def test_the_same_id_is_sent_once_and_survives_a_restart(self):
        self.assertEqual(self.post(), (200, b'{"ok":true}'))
        self.assertEqual(self.post(), (200, b'{"ok":true}'))
        self.start()
        self.assertEqual(self.status(), 200)
        self.assertEqual(len(self.smtp.mails), 1)

    def test_two_at_once(self):
        self.smtp.delay = 0.3
        with concurrent.futures.ThreadPoolExecutor(5) as pool:
            statuses = list(pool.map(lambda _: self.status(), range(5)))
        self.assertEqual(statuses, [200] * 5)
        self.assertEqual(len(self.smtp.mails), 1)

    def test_a_failed_try_does_not_count(self):
        self.smtp.data = "451 later"
        self.assertEqual(self.status(), 503)
        self.smtp.data = "250 queued"
        self.assertEqual(self.status(), 200)
        self.assertEqual(len(self.smtp.mails), 1)

    def test_an_error_at_quit_is_still_sent(self):
        self.smtp.drop_on_quit = True
        self.assertEqual(self.status(), 200)
        self.assertEqual(self.status(), 200)
        self.assertEqual(len(self.smtp.mails), 1)

    def test_only_hashes_are_kept_and_for_24_hours(self):
        self.status()
        db = sqlite3.connect(self.dir / "sent.db", isolation_level=None)
        self.addCleanup(db.close)
        self.assertEqual(db.execute("SELECT id FROM sent").fetchall(), [(hashlib.sha256(b"id-1").hexdigest(),)])
        self.assertNotIn(b"example", (self.dir / "sent.db").read_bytes())
        db.execute("UPDATE sent SET at = at - 86401")
        self.assertEqual(self.status(), 200)
        self.assertEqual(len(self.smtp.mails), 2)

    def test_a_database_that_cannot_be_written_sends_nothing(self):
        db = sqlite3.connect(self.dir / "sent.db", isolation_level=None)
        self.addCleanup(db.close)
        db.execute("CREATE TRIGGER full BEFORE INSERT ON sent BEGIN SELECT RAISE(ABORT, 'full'); END")
        self.assertEqual(self.status(), 500)
        self.assertEqual(self.smtp.mails, [])
        self.assertEqual(self.log.read_text(), "status=500 error=IntegrityError\n")


class Cap(Case):
    cap = 2

    def test_cap_counts_accepted_mails(self):
        self.smtp.data = "451 later"
        self.assertEqual(self.status(id="failed"), 503)
        self.smtp.data = "250 queued"
        self.assertEqual([self.status(id=i) for i in ("a", "b", "c")], [200, 200, 429])
        self.assertEqual(self.status(id="a"), 200, "a repeat is not a new mail")
        self.start()
        self.assertEqual(self.status(id="d"), 429)
        self.assertEqual(len(self.smtp.mails), 2)


class Default(Case):
    def test_the_cap_is_400_when_not_set(self):
        db = sqlite3.connect(self.dir / "sent.db", isolation_level=None)
        self.addCleanup(db.close)
        db.executemany("INSERT INTO sent VALUES (?, ?, 1)", [(str(i), int(time.time())) for i in range(399)])
        self.assertEqual([self.status(id="a"), self.status(id="b")], [200, 429])


class NoAllowFile(Case):
    allow = None

    def test_nobody_until_the_file_exists(self):
        self.assertEqual(self.status(), 403)
        self.allow_file.write_text("*\n")
        self.assertEqual(self.status(), 200, "read again for every mail")

    def test_a_file_that_cannot_be_read(self):
        self.allow_file.mkdir()
        self.assertEqual(self.status(), 403)
        self.assertEqual(self.smtp.mails, [])


class EmptyAllowFile(Case):
    allow = ""

    def test_nobody(self):
        self.assertEqual(self.status(), 403)
        self.allow_file.write_text("# *\n\n *.example.org\n@example.org\n")
        self.assertEqual(self.status(), 403)
        self.assertEqual(self.smtp.mails, [])


class AllowList(Case):
    allow = f"# testers\n {TO.upper()} \n"

    def test_listed_addresses_only(self):
        self.assertEqual(self.status(), 200)
        for i, to in enumerate(("other@example.org", "omeone@example.org", "someone@example.org.evil.example")):
            self.assertEqual(self.status(id=f"x{i}", to=to), 403, to)
        self.assertEqual(len(self.smtp.mails), 1)


class Postfix(Case):
    def test_recipient_refused_for_good(self):
        self.smtp.rcpt = "550 5.1.1 no such user"
        self.assertEqual(self.post(), (422, b'{"permanent":true}'))

    def test_everything_else_is_for_later(self):
        for where, reply in (
            ("rcpt", "450 4.2.0 greylisted"),
            # Our own setup refusing: not a fault of the address.
            ("rcpt", "554 5.7.1 relay access denied"),
            ("data", "451 4.7.1 milter"),
            ("data", "554 5.6.0 no"),
        ):
            self.smtp.rcpt, self.smtp.data = "250 ok", "250 queued"
            setattr(self.smtp, where, reply)
            self.assertEqual(self.post(), (503, b""), reply)
        self.assertEqual(self.smtp.mails, [])

    def test_down(self):
        self.smtp.shutdown()
        self.smtp.server_close()
        self.assertEqual(self.status(), 503)


class Log(Case):
    allow = f"{TO}\n"

    def test_one_status_per_request_and_nothing_personal(self):
        requests = [
            lambda: self.status(),
            lambda: self.status(),
            lambda: self.status(id="b", to="private@example.org"),
            lambda: self.status(secret="f" * 64),
            lambda: self.status(subject="secret-subject\n"),
            lambda: self.status(path="/secret-path"),
            lambda: self.status(method="secret-method"),
            lambda: self.raw(b"secret-request-line with too many words HTTP/1.1\r\n\r\n")[0],
        ]
        statuses = [send() for send in requests]
        self.smtp.rcpt = "550 5.1.1 " + TO
        statuses.append(self.status(id="c", subject="secret-subject"))
        self.assertEqual(statuses, [200, 200, 403, 401, 400, 404, 404, 400, 422])
        self.assertEqual(self.log.read_text().splitlines(), [f"status={s}" for s in statuses])


class Startup(Case):
    def refuses(self, **env):
        done = subprocess.run(
            [sys.executable, str(SCRIPT)], env={**self.environment(), "MAILER_SOCKET": str(self.dir / "t"), **env},
            capture_output=True, text=True, timeout=10,
        )
        self.assertNotEqual(done.returncode, 0)
        self.assertNotIn(SECRET[:16], done.stdout + done.stderr)
        self.assertFalse((self.dir / "t").exists())

    def test_without_a_good_secret_it_does_not_start(self):
        self.refuses(CREDENTIALS_DIRECTORY=str(self.dir / "nowhere"))
        (self.dir / "secret").write_text(SECRET[:31] + "\n")
        self.refuses()
        (self.dir / "secret").write_text(" " * 64)
        self.refuses()
        (self.dir / "secret").unlink()
        self.refuses()

    def test_a_cap_that_is_not_a_number(self):
        self.refuses(MAILER_DAILY_CAP="many")


class Bounces(Case):
    def send(self, key, queue):
        self.smtp.data = f"250 2.0.0 Ok: queued as {queue}"
        self.assertEqual(self.status(id=key), 200)

    def write(self, *lines, name="mail.log"):
        with (self.dir / "maillog" / name).open("a") as file:
            file.write("".join(lines))

    def bounces(self, after=0):
        status, body = self.post(json.dumps({"after": after}).encode(), path="/bounces")
        self.assertEqual(status, 200)
        return json.loads(body)

    def ids(self, after=0):
        return self.bounces(after)["ids"]

    def test_a_bounce_comes_back_as_the_id_of_the_mail(self):
        self.send("mail-a", "4AAAAAAAAAAA")
        self.send("mail-b", "4BBBBBBBBBBB")
        self.assertEqual(self.bounces(), {"ids": [], "cursor": 0})
        self.write(line("4BBBBBBBBBBB"), line("4ZZZZZZZZZZZ"))
        answer = self.bounces()
        self.assertEqual(answer["ids"], ["mail-b"])
        self.assertGreater(answer["cursor"], 0)

    def test_only_refusals_about_the_address(self):
        dead = ("5.1.1", "5.1.2", "5.1.3", "5.1.6", "5.1.10", "5.2.1")
        other = ("5.0.0", "5.1.0", "5.1.7", "5.1.8", "5.1.100", "5.2.0", "5.2.2", "5.3.0", "5.4.4", "5.7.1", "4.1.1", "4.4.1", "2.0.0")
        for i, dsn in enumerate(dead + other):
            self.send(f"m{i}", f"QUEUE{i:05}")
            self.write(line(f"QUEUE{i:05}", dsn=dsn))
        self.assertEqual(self.ids(), [f"m{i}" for i in range(len(dead))])

    def test_only_bounced_deliveries_of_the_smtp_client(self):
        self.send("m", "QUEUEAAAAA")
        self.write(
            line("QUEUEAAAAA", status="deferred"),
            line("QUEUEAAAAA", status="sent"),
            line("QUEUEAAAAA", status="expired"),
            line("QUEUEAAAAA", daemon="smtpd"),
            line("QUEUEAAAAA", daemon="postlog"),
            "Dec 30 12:00:00 mail postfix/smtp[1]: QUEUEAAAAA: host x said: 550 5.1.1 (in reply to DATA)\n",
        )
        self.assertEqual(self.ids(), [])

    def test_the_other_server_cannot_fake_anything_in_its_reply(self):
        self.send("victim", "QUEUEVICTIM")
        self.send("hostile", "QUEUEHOSTILE")
        fake = line("QUEUEVICTIM").rstrip("\n")
        self.write(
            line("QUEUEHOSTILE", dsn="4.0.0", status="deferred", said=fake),
            line("QUEUEHOSTILE", dsn="5.7.1", said=fake),
            line("QUEUEHOSTILE", dsn="5.7.1", said="x, dsn=5.1.1, status=bounced (y"),
            line("QUEUEHOSTILE", status="sent", said="QUEUEVICTIM: to=<a@b.de>, dsn=5.1.1, status=bounced ("),
            f"Dec 30 12:00:00 mail postfix/smtp[9]: warning: host said: {fake}\n",
            "x" + line("QUEUEVICTIM"),
        )
        self.assertEqual(self.ids(), [])

    def test_a_real_line_with_the_extra_fields(self):
        self.send("m", "QUEUEAAAAA")
        self.write(
            "2026-12-30T12:00:00.123456+01:00 mail postfix/smtp[5]: QUEUEAAAAA: to=<a+b=c@x.de>, orig_to=<y@x.de>, "
            "relay=none, conn_use=2, delay=0.1, delays=0.1/0/0/0, dsn=5.1.2, status=bounced (no such host)\n"
        )
        self.assertEqual(self.ids(), ["m"])

    def test_a_line_from_the_server_itself(self):
        # Copied from the log on 30 December 2026; the second with a dead address.
        real = (
            "2026-12-30T12:25:37.834895+00:00 hermes postfix/smtp[3713834]: B53FD21188: "
            "to=<nobody@does-not-exist-databerlin.invalid>, relay=none, delay=0.09, delays=0.05/0.04/0/0, dsn=5.4.4, "
            "status=bounced (Host or domain name not found. Name service error for name=x.invalid type=A: Host not found)\n"
        )
        self.send("m", "B53FD21188")
        self.write(real)
        self.assertEqual(self.ids(), [])
        self.write(real.replace("dsn=5.4.4", "dsn=5.1.1"))
        self.assertEqual(self.ids(), ["m"])

    def test_a_half_written_line_waits(self):
        self.send("m", "QUEUEAAAAA")
        whole = line("QUEUEAAAAA")
        self.write("Dec 30 11:00:00 mail postfix/qmgr[1]: start\n", whole[:60])
        self.assertEqual(self.ids(), [])
        self.write(whole[60:-1])
        self.assertEqual(self.ids(), [])
        self.write("\n")
        self.assertEqual(self.ids(), ["m"])

    def test_a_line_that_is_far_too_long_is_passed_over_whole(self):
        self.send("m", "QUEUEAAAAA")
        self.send("n", "QUEUEBBBBB")
        # Its second piece looks like a line of its own.
        self.write("first\n", "x" * 65536 + line("QUEUEAAAAA"), line("QUEUEBBBBB"))
        self.assertEqual(self.ids(), ["n"])

    def test_not_from_the_start_each_time_and_across_a_restart(self):
        self.send("m", "QUEUEAAAAA")
        self.write("first\n", line("QUEUEAAAAA"))
        cursor = self.bounces()["cursor"]
        db = sqlite3.connect(self.dir / "sent.db", isolation_level=None)
        self.addCleanup(db.close)
        db.execute("DELETE FROM bounced")
        self.start()
        self.assertEqual(self.ids(), [], "the old line is not read again")
        self.send("n", "QUEUEBBBBB")
        self.write(line("QUEUEBBBBB"))
        self.assertEqual(self.ids(cursor), ["n"])

    def test_rotation(self):
        for key in "abcd":
            self.send(key, f"QUEUE{key * 5}")
        log = self.dir / "maillog"
        self.write("day one\n", line("QUEUEaaaaa"))
        self.assertEqual(self.ids(), ["a"])
        # Written after the last look, then renamed; postfix may still write to
        # the old file until it is reloaded.
        self.write(line("QUEUEbbbbb"))
        (log / "mail.log").rename(log / "mail.log.1")
        (log / "mail.log").touch()
        self.assertEqual(self.ids(), ["a", "b"])
        self.write(line("QUEUEccccc"), name="mail.log.1")
        self.write("day two\n", line("QUEUEddddd"))
        self.assertEqual(sorted(self.ids()), ["a", "b", "c", "d"])
        (log / "mail.log.1").unlink()
        self.ids()
        db = sqlite3.connect(self.dir / "sent.db")
        self.addCleanup(db.close)
        self.assertEqual(db.execute("SELECT COUNT(*) FROM logs").fetchone(), (1,))

    def test_a_new_file_in_place_of_the_old_one_is_read_from_the_start(self):
        self.send("m", "QUEUEAAAAA")
        self.write("a long first line " + "y" * 500 + "\n")
        self.ids()
        (self.dir / "maillog" / "mail.log").write_text("new\n" + line("QUEUEAAAAA"))
        self.assertEqual(self.ids(), ["m"])

    def test_bounded_and_nothing_lost_before_the_cursor_moves(self):
        for i in range(120):
            self.send(f"m{i}", f"QUEUE{i:05}")
        self.write("".join(line(f"QUEUE{i:05}") for i in range(120)))
        first = self.bounces()
        self.assertEqual(len(first["ids"]), 50)
        self.assertEqual(self.bounces(), first, "a lost answer: asked again")
        got, answer = list(first["ids"]), first
        while answer["ids"]:
            answer = self.bounces(answer["cursor"])
            got += answer["ids"]
        self.assertEqual(got, [f"m{i}" for i in range(120)])

    def test_the_cursor_keeps_growing_after_a_rebuild(self):
        self.send("m", "QUEUEAAAAA")
        before = int(time.time() * 1000)
        self.write(line("QUEUEAAAAA"))
        self.assertGreaterEqual(self.bounces()["cursor"], before)

    def test_a_reused_queue_id_means_the_newer_mail(self):
        self.send("old", "QUEUEAAAAA")
        self.send("new", "QUEUEAAAAA")
        self.write(line("QUEUEAAAAA"))
        self.assertEqual(self.ids(), ["new"])

    def test_queue_ids_go_after_4_days_and_bounces_after_7(self):
        self.send("m", "QUEUEAAAAA")
        self.send("n", "QUEUEBBBBB")
        self.write("first\n", line("QUEUEAAAAA"))
        self.assertEqual(self.ids(), ["m"])
        db = sqlite3.connect(self.dir / "sent.db", isolation_level=None)
        self.addCleanup(db.close)
        db.execute("UPDATE queued SET at = at - 4 * 86400")
        db.execute("UPDATE bounced SET at = at - 7 * 86400")
        self.write(line("QUEUEBBBBB"))
        self.assertEqual(self.ids(), [])
        self.assertEqual(db.execute("SELECT COUNT(*) FROM queued").fetchone(), (0,))
        self.assertNotIn(b"example", (self.dir / "sent.db").read_bytes())

    def test_no_queue_id_in_the_reply_is_still_a_sent_mail(self):
        self.smtp.data = "250 ok"
        self.assertEqual(self.status(), 200)
        self.assertEqual(self.ids(), [])

    def test_no_log_yet_is_fine_but_no_directory_is_an_error(self):
        self.assertEqual(self.ids(), [])
        (self.dir / "maillog").rmdir()
        self.assertEqual(self.status(body=b'{"after": 0}', path="/bounces"), 503)

    def test_an_error_while_reading_loses_nothing(self):
        self.send("m", "QUEUEAAAAA")
        self.write("first\n", line("QUEUEAAAAA"))
        (self.dir / "maillog" / "mail.log.1").mkdir()
        self.assertEqual(self.status(body=b'{"after": 0}', path="/bounces"), 503)
        (self.dir / "maillog" / "mail.log.1").rmdir()
        self.assertEqual(self.ids(), ["m"])

    def test_signed_requests_only_and_not_exchangeable(self):
        ask = json.dumps({"after": 0}).encode()
        mail = json.dumps(self.mail()).encode()
        for kwargs in (
            dict(body=ask, path="/bounces", secret="f" * 64),
            dict(body=ask, path="/bounces", age=302),
            dict(body=ask, path="/bounces", signed_path="/send"),
            dict(body=mail, path="/send", signed_path="/bounces"),
        ):
            self.assertEqual(self.post(**kwargs), (401, b""), kwargs)
        self.assertEqual(self.smtp.mails, [])

    def test_only_a_cursor(self):
        for body in (b"", b"{}", b"[0]", b'{"after": -1}', b'{"after": "0"}', b'{"after": true}', b'{"after": 1.5}', b'{"after": 0, "x": 1}', b'{"after": 9007199254740992}'):
            self.assertEqual(self.status(body=body, path="/bounces"), 400, body)
        self.assertEqual(self.status(path="/bounces", method="GET", body=b""), 404)


if __name__ == "__main__":
    unittest.main()
