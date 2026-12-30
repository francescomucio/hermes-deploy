terraform {
  required_version = ">= 1.5"

  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "~> 1.49"
    }
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.27"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.8"
    }
  }

  backend "s3" {
    bucket = "hermes-tfstate"
    key    = "terraform.tfstate"
    region = "auto"

    endpoints = {
      s3 = "https://7cadc6a3832ed2aa72c806180287146f.eu.r2.cloudflarestorage.com"
    }

    skip_credentials_validation = true
    skip_requesting_account_id  = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    skip_s3_checksum            = true
    use_path_style              = true
  }
}

provider "hcloud" {
  token = var.hetzner_token
}

# Bootstrap token, created by hand (Terraform can't own its own credentials):
# Account → Cloudflare Tunnel Edit, Zone → DNS Edit + Zone Read on the zones.
provider "cloudflare" {
  api_token = var.cloudflare_api_token
}

resource "hcloud_ssh_key" "hermes" {
  name       = "hermes-key"
  public_key = var.ssh_public_key
}

resource "hcloud_firewall" "hermes" {
  name = "hermes-firewall"

  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = ["0.0.0.0/0", "::/0"]
  }
}

resource "hcloud_server" "hermes" {
  name        = "hermes"
  server_type = var.server_type
  # Only read on a server_type change. false = the disk grows with the new type
  # (cx33 → 80GB), which rules out downgrading below cx33 from then on.
  keep_disk    = false
  image        = "ubuntu-24.04"
  location     = var.location
  ssh_keys     = [hcloud_ssh_key.hermes.id]
  firewall_ids = [hcloud_firewall.hermes.id]

  user_data = templatefile("${path.module}/cloud-init.yaml", {
    deploy_public_key = var.deploy_public_key
  })

  # Backup before destroy — uses ssh-agent (deploy key must be loaded)
  provisioner "remote-exec" {
    when       = destroy
    on_failure = continue
    inline = [
      "if command -v rclone &> /dev/null && [ -f /usr/local/bin/hermes-backup ]; then echo '=== Pre-destroy backup ===' && /usr/local/bin/hermes-backup && echo '=== Backup complete ==='; else echo 'Backup not configured, skipping'; fi"
    ]
    connection {
      type  = "ssh"
      host  = self.ipv4_address
      user  = "root"
      agent = true
    }
  }
}

# Render config files with secrets (gitignored)
resource "local_file" "deploy_env" {
  filename        = "${path.module}/.rendered/hermes-deploy.env"
  file_permission = "0600"
  content         = <<-EOF
    HERMES_IMAGE_TAG=${var.hermes_image_tag}
    DEPLOY_REPO=${var.deploy_repo}
    DEPLOY_KEY=${jsonencode(var.deploy_key)}
    USER_TIMEZONE=${var.user_timezone}
    OLLAMA_API_KEY=${var.ollama_api_key}
    OLLAMA_MODEL=${var.ollama_model}
    CURSOR_API_KEY=${var.cursor_api_key}
    KITT_GITHUB_TOKEN=${var.kitt_github_token}
    BRUNO_GITHUB_TOKEN=${var.bruno_github_token}
    DISCORD_BOT_TOKEN=${var.discord_bot_token}
    DISCORD_ALLOWED_USERS=${var.discord_allowed_users}
    EMAIL_ADDRESS=${length(var.email_accounts) > 0 ? var.email_accounts[0].email : ""}
    EMAIL_PASSWORD=${length(var.email_accounts) > 0 ? var.email_accounts[0].password : ""}
    PROFILE_DISCORD_TOKENS='${jsonencode(var.profile_discord_tokens)}'
    R2_ACCESS_KEY_ID=${var.r2_access_key_id}
    R2_SECRET_ACCESS_KEY=${var.r2_secret_access_key}
    R2_ENDPOINT=${var.r2_endpoint}
    REDDIT_USERNAME=${var.reddit_username}
    REDDIT_PASSWORD=${var.reddit_password}
    BLIND_USERNAME=${var.blind_username}
    BLIND_PASSWORD=${var.blind_password}
    DARIO_API_KEY=${var.dario_api_key}
    HOME_VPN_WEB_ACTIVE=${local.home_vpn_web_active}
    FORCE_RESTORE=${var.force_restore}
  EOF
}

# Parts of the setup that run as their own null_resource (below), each with
# an env file holding only what that part needs — so e.g. rotating the home
# VPN keys re-runs only setup-home-vpn.sh, not the whole Hermes setup.
locals {
  home_vpn_enabled = nonsensitive(
    var.home_vpn_client_private_key != "" && var.home_vpn_server_public_key != "" && var.home_vpn_endpoint != ""
  )
  home_vpn_web_active     = local.home_vpn_enabled && var.home_vpn_web
  home_vpn_camofox_active = local.home_vpn_enabled && var.home_vpn_camofox
}

resource "local_file" "home_vpn_env" {
  filename        = "${path.module}/.rendered/hermes-home-vpn.env"
  file_permission = "0600"
  content         = <<-EOF
    HOME_VPN_ENDPOINT=${var.home_vpn_endpoint}
    HOME_VPN_SERVER_PUBLIC_KEY=${var.home_vpn_server_public_key}
    HOME_VPN_CLIENT_PRIVATE_KEY=${var.home_vpn_client_private_key}
    HOME_VPN_CLIENT_ADDRESS=${var.home_vpn_client_address}
    DISCORD_BOT_TOKEN=${var.discord_bot_token}
    DISCORD_ALLOWED_USERS=${var.discord_allowed_users}
  EOF
}

resource "local_file" "searxng_env" {
  filename        = "${path.module}/.rendered/hermes-searxng.env"
  file_permission = "0600"
  content         = <<-EOF
    HOME_VPN_WEB_ACTIVE=${local.home_vpn_web_active}
  EOF
}

resource "local_file" "camofox_env" {
  filename        = "${path.module}/.rendered/hermes-camofox.env"
  file_permission = "0600"
  content         = <<-EOF
    CAMOFOX_API_KEY=${var.camofox_api_key}
    HOME_VPN_CAMOFOX_ACTIVE=${local.home_vpn_camofox_active}
  EOF
}

resource "local_file" "dario_env" {
  filename        = "${path.module}/.rendered/hermes-dario.env"
  file_permission = "0600"
  content         = <<-EOF
    DARIO_API_KEY=${var.dario_api_key}
  EOF
}

resource "local_file" "deploy_key_file" {
  filename        = "${path.module}/.rendered/deploy_key"
  file_permission = "0600"
  content         = var.deploy_key
}

resource "local_file" "himalaya_config" {
  filename        = "${path.module}/.rendered/himalaya-config.toml"
  file_permission = "0600"
  content = templatefile("${path.module}/himalaya.toml.tftpl", {
    email_accounts = var.email_accounts
  })
}

# Hermes setup: clone repos, pull image, configure
resource "null_resource" "hermes_setup" {
  triggers = {
    server_id = hcloud_server.hermes.id
    env_hash  = local_file.deploy_env.content_sha256
    script_hash = sha256(join("", [
      file("${path.module}/scripts/setup-hermes.sh"),
      file("${path.module}/scripts/restore-backup.sh"),
    ]))
  }

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["cloud-init status --wait || true", "install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.deploy_env.filename
    destination = "/root/.deploy-staging/setup.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-hermes.sh"
    destination = "/tmp/setup-hermes.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-hermes.sh && /tmp/setup-hermes.sh /root/.deploy-staging/setup.env"]
  }

  # Restore from R2 backup (fresh deploy gets latest data)
  provisioner "file" {
    source      = "${path.module}/scripts/restore-backup.sh"
    destination = "/tmp/restore-backup.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/restore-backup.sh && /tmp/restore-backup.sh /root/.deploy-staging/setup.env; rc=$?; rm -f /root/.deploy-staging/setup.env; exit $rc"]
  }
}

# Home VPN egress: wireproxy + gost front proxy + health check/alerts.
resource "null_resource" "hermes_home_vpn" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    env_hash    = local_file.home_vpn_env.content_sha256
    script_hash = filesha256("${path.module}/scripts/setup-home-vpn.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.home_vpn_env.filename
    destination = "/root/.deploy-staging/hermes-home-vpn.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-home-vpn.sh"
    destination = "/tmp/setup-home-vpn.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-home-vpn.sh && /tmp/setup-home-vpn.sh"]
  }
}

# Send-only mail for databerlin.net's job alerts. No env file: it needs no secret.
resource "null_resource" "hermes_mail" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    script_hash = filesha256("${path.module}/scripts/setup-mail.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-mail.sh"
    destination = "/tmp/setup-mail.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-mail.sh && /tmp/setup-mail.sh"]
  }
}

# SearXNG settings (the searxng container itself is in the Hermes compose stack).
resource "null_resource" "hermes_searxng" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    env_hash    = local_file.searxng_env.content_sha256
    script_hash = filesha256("${path.module}/scripts/setup-searxng.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.searxng_env.filename
    destination = "/root/.deploy-staging/hermes-searxng.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-searxng.sh"
    destination = "/tmp/setup-searxng.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-searxng.sh && /tmp/setup-searxng.sh"]
  }
}

# Camofox browser server. After the home VPN so its proxy port exists, and
# after setup-hermes.sh/restore-backup.sh so a fresh install can log in to
# Reddit right away.
resource "null_resource" "hermes_camofox" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    env_hash    = local_file.camofox_env.content_sha256
    script_hash = filesha256("${path.module}/scripts/setup-camofox.sh")
  }

  depends_on = [null_resource.hermes_setup, null_resource.hermes_home_vpn]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.camofox_env.filename
    destination = "/root/.deploy-staging/hermes-camofox.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-camofox.sh"
    destination = "/tmp/setup-camofox.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-camofox.sh && /tmp/setup-camofox.sh"]
  }
}

# dario router (optional; the script removes the container when DARIO_API_KEY is unset).
resource "null_resource" "hermes_dario" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    env_hash    = local_file.dario_env.content_sha256
    script_hash = filesha256("${path.module}/scripts/setup-dario.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.dario_env.filename
    destination = "/root/.deploy-staging/hermes-dario.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-dario.sh"
    destination = "/tmp/setup-dario.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-dario.sh && /tmp/setup-dario.sh"]
  }
}

# Profile deployment: SOUL.md, himalaya config
resource "null_resource" "hermes_profiles" {
  triggers = {
    server_id = hcloud_server.hermes.id
    profiles_hash = sha256(join("", [
      file("${path.module}/../profiles/default/SOUL.md"),
      file("${path.module}/../profiles/bruno-barbieri/SOUL.md"),
      file("${path.module}/../profiles/calvino/SOUL.md"),
      file("${path.module}/../profiles/cannavacciuolo/SOUL.md"),
      file("${path.module}/../profiles/coder/SOUL.md"),
      file("${path.module}/../profiles/researcher/SOUL.md"),
      file("${path.module}/scripts/deploy-profiles.sh"),
      join("", [for f in sort(fileset("${path.module}/../plugins", "**")) : filesha256("${path.module}/../plugins/${f}")]),
      local_file.himalaya_config.content_sha256,
    ]))
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.deploy_env.filename
    destination = "/root/.deploy-staging/profiles.env"
  }

  provisioner "file" {
    source      = local_file.himalaya_config.filename
    destination = "/root/.deploy-staging/himalaya-config.toml"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/deploy-profiles.sh"
    destination = "/tmp/deploy-profiles.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/deploy-profiles.sh && /tmp/deploy-profiles.sh /root/.deploy-staging/profiles.env; rc=$?; rm -f /root/.deploy-staging/profiles.env /root/.deploy-staging/himalaya-config.toml; exit $rc"]
  }
}

# Post-deploy health check: runs on every apply (always_run), fails the
# apply loudly if anything's actually broken instead of leaving it for
# someone to discover later via manual SSH checks.
resource "null_resource" "hermes_verify" {
  triggers = {
    always_run = timestamp()
  }

  depends_on = [
    null_resource.hermes_setup,
    null_resource.hermes_profiles,
    null_resource.hermes_home_vpn,
    null_resource.hermes_mail,
    null_resource.hermes_searxng,
    null_resource.hermes_camofox,
    null_resource.hermes_dario,
  ]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.deploy_env.filename
    destination = "/root/.deploy-staging/verify.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/verify-deploy.sh"
    destination = "/tmp/verify-deploy.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/verify-deploy.sh && /tmp/verify-deploy.sh /root/.deploy-staging/verify.env; rc=$?; rm -f /root/.deploy-staging/verify.env; exit $rc"]
  }
}

# R2 backup: daily sync of Hermes data to Cloudflare R2 (03:00 UTC)
resource "null_resource" "hermes_backups" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    script_hash = filesha256("${path.module}/scripts/setup-backups.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.deploy_env.filename
    destination = "/root/.deploy-staging/backups.env"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-backups.sh"
    destination = "/tmp/setup-backups.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-backups.sh && /tmp/setup-backups.sh /root/.deploy-staging/backups.env; rc=$?; rm -f /root/.deploy-staging/backups.env; exit $rc"]
  }
}

# Disk cleanup: weekly cache/log/scratch pruning so / doesn't silently fill
# up (see terraform/scripts/setup-disk-cleanup.sh for what it touches).
# Added 2026-09-07 after a full disk took the hermes container down.
resource "null_resource" "hermes_disk_cleanup" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    script_hash = filesha256("${path.module}/scripts/setup-disk-cleanup.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-disk-cleanup.sh"
    destination = "/tmp/setup-disk-cleanup.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-disk-cleanup.sh && /tmp/setup-disk-cleanup.sh"]
  }
}

# Live → repo snapshot: daily mirror of config.yaml and agent-written skills
# into the private francescomucio/hermes-live (Hermes is their source of
# truth). A fresh server generates a new deploy key: the apply prints it, and
# it has to be added (write access) to hermes-live before snapshots can push.
resource "null_resource" "hermes_snapshot" {
  triggers = {
    server_id   = hcloud_server.hermes.id
    script_hash = filesha256("${path.module}/scripts/setup-snapshot.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-snapshot.sh"
    destination = "/tmp/setup-snapshot.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-snapshot.sh && /tmp/setup-snapshot.sh"]
  }
}

# Umami (optional): self-hosted analytics in its own compose stack
# (/opt/umami: umami + postgres + cloudflared), reachable only through the
# Cloudflare Tunnel below — no ports opened on the server firewall.
locals {
  umami_enabled = var.umami_hostname != ""
  # Zone = the last two labels of the hostname (stats.untitleddata.company → untitleddata.company)
  umami_zone = join(".", slice(split(".", var.umami_hostname), max(0, length(split(".", var.umami_hostname)) - 2), length(split(".", var.umami_hostname))))
}

data "cloudflare_zone" "umami" {
  count  = local.umami_enabled ? 1 : 0
  filter = { name = local.umami_zone }
}

resource "random_bytes" "tunnel_secret" {
  count  = local.umami_enabled ? 1 : 0
  length = 32
}

# Locally-managed tunnel (config_src = "local"): the ingress rules live in
# /opt/umami/cloudflared/config.yml, written by setup-umami.sh.
resource "cloudflare_zero_trust_tunnel_cloudflared" "hermes" {
  count         = local.umami_enabled ? 1 : 0
  account_id    = var.cloudflare_account_id
  name          = "hermes"
  config_src    = "local"
  tunnel_secret = random_bytes.tunnel_secret[0].base64
}

resource "cloudflare_dns_record" "umami" {
  count   = local.umami_enabled ? 1 : 0
  zone_id = data.cloudflare_zone.umami[0].zone_id
  name    = var.umami_hostname
  type    = "CNAME"
  content = "${cloudflare_zero_trust_tunnel_cloudflared.hermes[0].id}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "Umami on the hermes VPS (Cloudflare Tunnel, managed by Terraform)"
}

# Job alert mails (optional): databerlin.net's Worker posts them to
# databerlin-mailer on this server, through the same tunnel (and so only with
# Umami, which runs cloudflared).
locals {
  mailer_enabled = var.mailer_hostname != ""
  mailer_zone    = join(".", slice(split(".", var.mailer_hostname), max(0, length(split(".", var.mailer_hostname)) - 2), length(split(".", var.mailer_hostname))))
}

data "cloudflare_zone" "mailer" {
  count  = local.mailer_enabled ? 1 : 0
  filter = { name = local.mailer_zone }
}

resource "cloudflare_dns_record" "mailer" {
  count   = local.mailer_enabled ? 1 : 0
  zone_id = data.cloudflare_zone.mailer[0].zone_id
  name    = var.mailer_hostname
  type    = "CNAME"
  content = "${one(cloudflare_zero_trust_tunnel_cloudflared.hermes[*].id)}.cfargotunnel.com"
  proxied = true
  ttl     = 1
  comment = "Job alert mails to the hermes VPS (Cloudflare Tunnel, managed by Terraform)"

  lifecycle {
    precondition {
      condition     = local.umami_enabled
      error_message = "mailer_hostname needs umami_hostname: the tunnel runs next to Umami."
    }
  }
}

resource "null_resource" "hermes_mailer" {
  count = local.mailer_enabled ? 1 : 0

  triggers = {
    server_id   = hcloud_server.hermes.id
    script_hash = sha256(join("", [for f in ["setup-mailer.sh", "databerlin-mailer"] : filesha256("${path.module}/scripts/${f}")]))
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-mailer.sh"
    destination = "/tmp/setup-mailer.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/databerlin-mailer"
    destination = "/tmp/databerlin-mailer"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-mailer.sh && /tmp/setup-mailer.sh"]
  }
}

resource "local_file" "umami_env" {
  count           = local.umami_enabled ? 1 : 0
  filename        = "${path.module}/.rendered/umami.env"
  file_permission = "0600"
  content         = <<-EOF
    UMAMI_HOSTNAME=${var.umami_hostname}
    UMAMI_APP_SECRET=${var.umami_app_secret}
    UMAMI_HASH_SALT=${var.umami_hash_salt}
    UMAMI_DB_PASSWORD=${var.umami_db_password}
    TUNNEL_ID=${cloudflare_zero_trust_tunnel_cloudflared.hermes[0].id}${local.mailer_enabled ? "\nMAILER_HOSTNAME=${var.mailer_hostname}" : ""}
  EOF
}

# Same format as the credentials file `cloudflared tunnel create` writes
resource "local_file" "umami_tunnel_credentials" {
  count           = local.umami_enabled ? 1 : 0
  filename        = "${path.module}/.rendered/umami-tunnel.json"
  file_permission = "0600"
  content = jsonencode({
    AccountTag   = var.cloudflare_account_id
    TunnelID     = cloudflare_zero_trust_tunnel_cloudflared.hermes[0].id
    TunnelSecret = random_bytes.tunnel_secret[0].base64
  })
}

resource "null_resource" "hermes_umami" {
  count = local.umami_enabled ? 1 : 0

  triggers = {
    server_id   = hcloud_server.hermes.id
    env_hash    = local_file.umami_env[0].content_sha256
    creds_hash  = local_file.umami_tunnel_credentials[0].content_sha256
    script_hash = filesha256("${path.module}/scripts/setup-umami.sh")
    weekly_hash = sha256(join("", [for f in ["databerlin-weekly", "databerlin-weekly-image/draw.py", "databerlin-weekly-image/logo.png"] : filesha256("${path.module}/scripts/${f}")]))
  }

  # The mailer first: cloudflared needs its group and its socket's directory.
  depends_on = [null_resource.hermes_setup, null_resource.hermes_backups, null_resource.hermes_mailer]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_file.umami_env[0].filename
    destination = "/root/.deploy-staging/umami.env"
  }

  provisioner "file" {
    source      = local_file.umami_tunnel_credentials[0].filename
    destination = "/root/.deploy-staging/umami-tunnel.json"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-umami.sh"
    destination = "/tmp/setup-umami.sh"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/databerlin-weekly"
    destination = "/tmp/databerlin-weekly"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/databerlin-weekly-image"
    destination = "/tmp"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-umami.sh && /tmp/setup-umami.sh"]
  }
}

# Self-hosted GitHub Actions runners for the private site repos: one fresh,
# firewalled container per job, nothing shared with Hermes or Umami.
locals {
  runners_enabled = nonsensitive(length(var.github_runners)) > 0
}

resource "local_sensitive_file" "github_runners" {
  count           = local.runners_enabled ? 1 : 0
  filename        = "${path.module}/.rendered/github-runners.tsv"
  file_permission = "0600"
  content         = join("", [for name, r in var.github_runners : "${name}\t${r.url}\t${r.token}\n"])
}

resource "null_resource" "hermes_runners" {
  count = local.runners_enabled ? 1 : 0

  triggers = {
    server_id    = hcloud_server.hermes.id
    runners_hash = local_sensitive_file.github_runners[0].content_sha256
    script_hash  = filesha256("${path.module}/scripts/setup-runner.sh")
  }

  depends_on = [null_resource.hermes_setup]

  connection {
    type        = "ssh"
    host        = hcloud_server.hermes.ipv4_address
    user        = "root"
    private_key = var.deploy_key
  }

  provisioner "remote-exec" {
    inline = ["install -d -m 700 /root/.deploy-staging"]
  }

  provisioner "file" {
    source      = local_sensitive_file.github_runners[0].filename
    destination = "/root/.deploy-staging/github-runners.tsv"
  }

  provisioner "file" {
    source      = "${path.module}/scripts/setup-runner.sh"
    destination = "/tmp/setup-runner.sh"
  }

  provisioner "remote-exec" {
    inline = ["chmod +x /tmp/setup-runner.sh && /tmp/setup-runner.sh"]
  }
}
