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
        self.start()

    def environment(self):
        env = {
            "PATH": os.environ["PATH"],
            "CREDENTIALS_DIRECTORY": str(self.dir),
            "STATE_DIRECTORY": str(self.dir),
            "MAILER_ALLOW_FILE": str(self.allow_file),
            "MAILER_SOCKET": self.socket,
            "MAILER_SMTP_PORT": str(self.smtp.server_address[1]),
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

    def post(self, body=None, *, path="/send", method="POST", secret=SECRET, age=0, signed=None, http=None, **fields):
        if body is None:
            body = json.dumps(self.mail(**fields)).encode()
        stamp = str(int(time.time()) - age)
        signature = hmac.new(secret.encode(), stamp.encode() + b"." + (signed or body), hashlib.sha256).hexdigest()
        sent = {"Content-Length": str(len(body)), "X-Timestamp": stamp, "X-Signature": signature, **(http or {})}
        head = "".join(f"{name}: {value}\r\n" for name, value in sent.items() if value is not None)
        return self.raw(f"{method} {path} HTTP/1.1\r\nHost: x\r\n{head}\r\n".encode("latin-1") + body)

    @staticmethod
    def mail(**fields):
        mail = {"id": "id-1", "to": TO, "subject": "3 new jobs", "text": "Hello\nsecret-content", **fields}
        return {name: value for name, value in mail.items() if value is not None}

    def status(self, **kwargs):
        return self.post(**kwargs)[0]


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


if __name__ == "__main__":
    unittest.main()
