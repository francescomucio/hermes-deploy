#!/usr/bin/env bash
# Send-only mail for databerlin.net's job alerts (jobs-alert@databerlin.net).
# Run as root on hermes; safe to run again. Nothing is received: Postfix listens
# on 127.0.0.1 only, and mail for databerlin.net keeps going to Google.
# DNS (mail. A, SPF, DKIM) is in data-berlin-jobs/infra, reverse DNS in the
# Hetzner console. Prints the DKIM record at the end; the private key never
# leaves /etc/opendkim.
set -euo pipefail

NAME=mail.databerlin.net
DOMAIN=databerlin.net
SELECTOR=hermes1
KEYS=/etc/opendkim/keys/$DOMAIN

export DEBIAN_FRONTEND=noninteractive
debconf-set-selections <<< "postfix postfix/main_mailer_type select No configuration"
apt-get update -qq
apt-get install -y -qq postfix opendkim opendkim-tools ca-certificates >/dev/null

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
SignHeaders            *,+list-unsubscribe,+list-unsubscribe-post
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
  "maximal_queue_lifetime = 1d" \
  "bounce_queue_lifetime = 1d"
# Cron and system mail had nowhere to go before Postfix either.
cat > /etc/aliases <<'CONF'
postmaster: root
root: /dev/null
CONF
newaliases

systemctl enable -q opendkim postfix
systemctl restart opendkim postfix

postfix check
echo "listening: $(ss -tlnH | awk '$4 ~ /:(25|8891)$/ {print $4}' | tr '\n' ' ')"
echo "DKIM record $SELECTOR._domainkey.$DOMAIN:"
cat "$KEYS/$SELECTOR.txt"
