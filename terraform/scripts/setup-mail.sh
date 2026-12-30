#!/usr/bin/env bash
# Send-only mail for databerlin.net's job alerts (jobs-alert@databerlin.net).
# Run by Terraform (null_resource.hermes_mail); safe to run again. Nothing is received: Postfix listens
# on 127.0.0.1 only, and mail for databerlin.net keeps going to Google.
# DNS (mail. A, SPF, DKIM) is in data-berlin-jobs/infra, reverse DNS in the
# Hetzner console. Prints the DKIM record at the end; the private key never
# leaves /etc/opendkim.
# A rebuilt server makes a new key, on purpose: the old one is not in the
# backups. The check at the end then says that DNS needs the new record, and
# reverse DNS and SPF need the new address.
# Delivers straight to the other side: Hetzner opened the outgoing mail ports for
# this account on request (December 2026).
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }

NAME=mail.databerlin.net
DOMAIN=databerlin.net
SELECTOR=hermes1
KEYS=/etc/opendkim/keys/$DOMAIN

export DEBIAN_FRONTEND=noninteractive
debconf-set-selections <<< "postfix postfix/main_mailer_type select No configuration"
# On a new server other setup scripts and unattended-upgrades use apt at the same
# time. Lock::Timeout covers installing; the package lists have a lock without one.
for try in 1 2 3 4 5 6 7 8 9 10 11 12; do
  apt-get update -qq && break
  [ "$try" -lt 12 ] || { echo "apt-get update keeps failing" >&2; exit 1; }
  sleep 10
done
apt-get -o DPkg::Lock::Timeout=300 install -y -qq postfix opendkim opendkim-tools ca-certificates >/dev/null

# --- DKIM: signs what this machine sends as @databerlin.net
install -d -m 750 -o root -g opendkim /etc/opendkim /etc/opendkim/keys "$KEYS"
if [ ! -f "$KEYS/$SELECTOR.private" ]; then
  opendkim-genkey -b 2048 -d "$DOMAIN" -s "$SELECTOR" -D "$KEYS"
fi
chown opendkim:opendkim "$KEYS/$SELECTOR.private"
chmod 600 "$KEYS/$SELECTOR.private"
cat > /etc/opendkim.conf <<CONF
Syslog                 yes
UMask                  007
Mode                   s
Canonicalization       relaxed/relaxed
Domain                 $DOMAIN
Selector               $SELECTOR
KeyFile                $KEYS/$SELECTOR.private
OversignHeaders        From
SignHeaders            *,+list-unsubscribe-post
InternalHosts          127.0.0.1
Socket                 inet:8891@127.0.0.1
PidFile                /run/opendkim/opendkim.pid
UserID                 opendkim
CONF

# --- Postfix
[ -f /etc/postfix/main.cf ] || touch /etc/postfix/main.cf
postconf -e \
  "compatibility_level = 3.6" \
  "myhostname = $NAME" \
  "myorigin = \$myhostname" \
  "mydestination = \$myhostname, localhost" \
  "local_recipient_maps = \$alias_maps" \
  "alias_maps = hash:/etc/aliases" \
  "alias_database = hash:/etc/aliases" \
  "inet_interfaces = loopback-only" \
  "inet_protocols = ipv4" \
  "mynetworks = 127.0.0.0/8" \
  "relayhost =" \
  "smtpd_relay_restrictions = permit_mynetworks, reject" \
  "smtp_tls_security_level = may" \
  "smtp_tls_CAfile = /etc/ssl/certs/ca-certificates.crt" \
  "smtp_tls_loglevel = 1" \
  "smtpd_milters = inet:127.0.0.1:8891" \
  "non_smtpd_milters = inet:127.0.0.1:8891" \
  "milter_default_action = tempfail" \
  "maillog_file = /var/log/postfix/mail.log" \
  "enable_long_queue_ids = yes" \
  "maximal_queue_lifetime = 1d" \
  "bounce_queue_lifetime = 1d"
# The log holds the addresses we send to: its own file, so that it goes after 7
# days (databerlin.net's privacy notice says so) and not with the system logs.
# Its own group, so that databerlin-mailer reads this log (for bounces) and no
# other, which group adm would allow. setgid: files postfix creates get it too.
getent group postfix-log >/dev/null || groupadd --system postfix-log
install -d -m 2750 -o root -g postfix-log /var/log/postfix
[ -e /var/log/postfix/mail.log ] || touch /var/log/postfix/mail.log  # before postfix does, with its own mode
find /var/log/postfix -maxdepth 1 -type f -name 'mail.log*' -exec chgrp postfix-log {} + -exec chmod 640 {} +
cat > /etc/logrotate.d/databerlin-mail <<'CONF'
/var/log/postfix/mail.log {
	daily
	rotate 6
	maxage 7
	missingok
	notifempty
	create 640 root postfix-log
	postrotate
		/usr/sbin/postfix reload >/dev/null 2>&1 || true
	endscript
}
CONF
# This script owns /etc/aliases: add names here, not on the server. Cron and
# system mail had nowhere to go before Postfix either.
cat > /etc/aliases <<'CONF'
postmaster: root
root: /dev/null
CONF
newaliases

systemctl enable -q opendkim postfix
systemctl restart opendkim postfix

postfix check
for port in 25 8891; do
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [ -z "$(ss -tlnH "src 127.0.0.1 and sport = :$port")" ] || continue 2
    sleep 1
  done
  echo "nothing listens on 127.0.0.1:$port" >&2
  exit 1
done
open=$(ss -tlnH "sport = :25 or sport = :8891" | awk '$4 !~ /^127\.0\.0\.1:/ {print $4}')
[ -z "$open" ] || { echo "reachable from outside: $open" >&2; exit 1; }

# Not an error: on a new server the record can only be published after this ran.
if opendkim-testkey -d "$DOMAIN" -s "$SELECTOR" -k "$KEYS/$SELECTOR.private"; then
  echo "DKIM: the record in DNS matches the key on this server"
else
  echo "WARNING: DKIM record in DNS missing or for another key. Send nothing until"
  echo "$SELECTOR._domainkey.$DOMAIN is this TXT record (data-berlin-jobs/infra):"
  grep -o '"[^"]*"' "$KEYS/$SELECTOR.txt" | tr -d '"\n'
  echo
  echo "New server? Then SPF, $NAME and reverse DNS need its address too."
fi
