#!/usr/bin/env bash
# The receiver for databerlin.net's job alert mails (databerlin-mailer): the
# Worker posts to it through the Cloudflare Tunnel, it hands the mail to the
# local Postfix (setup-mail.sh). Run as root on hermes with
# databerlin-mailer next to this file; safe to run again. Terraform does that
# when mailer_hostname is set.
#
# By hand, once, on the server:
#  - who may get mail: /etc/databerlin-mailer/allow, one address per line, or a
#    single * for everybody. Without the file every mail is refused.
#      install -m 640 -g databerlin-mailer /dev/null /etc/databerlin-mailer/allow
#      nano /etc/databerlin-mailer/allow
#  - the Worker needs the same secret (/etc/databerlin-mailer/secret) as
#    ALERTS_MAIL_SECRET. Pipe it into wrangler; don't print or save it.
# Daily cap: 400; change with `systemctl edit databerlin-mailer`
# (Environment=MAILER_DAILY_CAP=...).
set -euo pipefail

NAME=databerlin-mailer
HERE=$(cd "$(dirname "$0")" && pwd)
ETC=/etc/$NAME

# Made by setup-mail.sh, which owns the log; here so the service starts anyway.
getent group postfix-log >/dev/null || groupadd --system postfix-log
id -u $NAME >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin $NAME

install -m 755 -o root -g root "$HERE/$NAME" /usr/local/bin/$NAME
install -d -m 750 -o root -g $NAME $ETC
if [ ! -s $ETC/secret ]; then
  # No newline: the Worker's copy must be the same, byte for byte.
  (umask 077 && openssl rand -hex 32 | tr -d '\n' > $ETC/secret)
fi
chown root:root $ETC/secret
chmod 600 $ETC/secret

# The socket's directory is mounted into cloudflared, so it has to stay the same
# directory across restarts and exist before Docker starts: tmpfiles, not
# RuntimeDirectory=.
echo "d /run/$NAME 0750 $NAME $NAME -" > /etc/tmpfiles.d/$NAME.conf
systemd-tmpfiles --create /etc/tmpfiles.d/$NAME.conf

cat > /etc/systemd/system/$NAME.service <<'UNIT'
[Unit]
Description=Takes databerlin.net's job alert mails for Postfix
After=network.target postfix.service

[Service]
ExecStart=/usr/local/bin/databerlin-mailer
User=databerlin-mailer
Group=databerlin-mailer
# To read /var/log/postfix for bounces, and nothing else there is to read with it.
SupplementaryGroups=postfix-log
LoadCredential=secret:/etc/databerlin-mailer/secret
StateDirectory=databerlin-mailer
StateDirectoryMode=0700
ReadWritePaths=/run/databerlin-mailer
Restart=on-failure
RestartSec=5

NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectClock=yes
ProtectHostname=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
ProtectProc=invisible
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
SystemCallArchitectures=native
SystemCallFilter=@system-service
# Network: the Unix socket, and Postfix on this machine.
RestrictAddressFamilies=AF_UNIX AF_INET
IPAddressDeny=any
IPAddressAllow=localhost
UMask=0077
MemoryMax=128M
TasksMax=64

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable -q $NAME
systemctl restart $NAME
sleep 1
systemctl is-active -q $NAME || { journalctl -u $NAME -n 20 --no-pager; exit 1; }

[ -f $ETC/allow ] || echo "NOTE: $ETC/allow is missing, so every mail is refused."
echo "=== $NAME is running ==="
