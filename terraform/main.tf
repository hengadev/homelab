provider "hcloud" {
  token = var.hcloud_token
}

provider "cloudflare" {
  alias   = "homelab"
  api_token = var.cloudflare_api_token
}

provider "aws" {
  region = var.aws_region
  # Credentials read from environment: AWS_PROFILE (local CLI profile)
}

# SSH Key resource
resource "hcloud_ssh_key" "homelab" {
  name       = "homelab-deploy-key"
  public_key = var.ssh_public_key
}

# Firewall - only allow necessary ports
resource "hcloud_firewall" "homelab" {
  name = "homelab-firewall"
  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "22"
    source_ips = ["0.0.0.0/0", "::/0"]
  }
  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "80"
    source_ips = ["0.0.0.0/0", "::/0"]
  }
  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "443"
    source_ips = ["0.0.0.0/0", "::/0"]
  }
  rule {
    direction  = "in"
    protocol   = "udp"
    port       = "443"
    source_ips = ["0.0.0.0/0", "::/0"]
  }
  # RustDesk (docker-compose.yml): 21115 NAT test, 21116 ID and hole
  # punching (TCP and UDP), 21117 relay. IPv4 only, like its DNS record.
  rule {
    direction  = "in"
    protocol   = "tcp"
    port       = "21115-21117"
    source_ips = ["0.0.0.0/0"]
  }
  rule {
    direction  = "in"
    protocol   = "udp"
    port       = "21116"
    source_ips = ["0.0.0.0/0"]
  }

  apply_to {
    label_selector = "homelab"
  }
}

# cloud-init creates deploy user with passwordless sudo. Kept as a local
# (rather than inline in each resource) so the temporary migration server
# below can share byte-for-byte identical user_data — the Hetzner API only
# ever returns a SHA1 hash of user_data on read-back, never the raw content,
# so referencing hcloud_server.homelab.user_data directly silently passes
# that hash as the new server's cloud-init instead of the real config.
locals {
  deploy_user_cloud_init = <<-EOT
  #cloud-config
  users:
    - name: deploy
      sudo: ALL=(ALL) NOPASSWD:ALL
      shell: /bin/bash
      ssh_authorized_keys:
        - ${var.ssh_public_key}
  EOT
}

# Server with cloud-init to create deploy user
resource "hcloud_server" "homelab" {
  name        = "homelab-02"
  server_type = var.server_type
  location    = var.server_location
  image       = var.server_image
  ssh_keys    = [hcloud_ssh_key.homelab.id]
  firewall_ids = [hcloud_firewall.homelab.id]
  labels      = { homelab = "true" }
  user_data   = local.deploy_user_cloud_init
}

# S3 bucket for Vaultwarden backups
resource "aws_s3_bucket" "backup" {
  bucket = var.backup_s3_bucket

  tags = {
    Name       = "homelab-vaultwarden-backup"
    managed-by = "terraform"
  }
}

resource "aws_s3_bucket_versioning" "backup" {
  bucket = aws_s3_bucket.backup.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id

  rule {
    id     = "expire-old-backups"
    status = "Enabled"

    filter {}

    # Safety net behind backup.sh's own 30-day pruning of current objects.
    expiration {
      days = 90
    }

    # Versioning is enabled on this bucket, so a deleted object's prior
    # version becomes "noncurrent" instead of disappearing — without this,
    # pruned backups keep costing storage forever.
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

resource "aws_s3_bucket_public_access_block" "backup" {
  bucket = aws_s3_bucket.backup.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Dedicated IAM user for the backup container (scoped to backup bucket only)
resource "aws_iam_user" "backup" {
  name = "homelab-vaultwarden-backup"

  tags = {
    managed-by = "terraform"
  }
}

resource "aws_iam_user_policy" "backup" {
  name = "homelab-vaultwarden-backup-s3"
  user = aws_iam_user.backup.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.backup.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = aws_s3_bucket.backup.arn
      }
    ]
  })
}

resource "aws_iam_access_key" "backup" {
  user = aws_iam_user.backup.name
}

# Cloudflare DNS records for homelab (henga.dev)
resource "cloudflare_record" "root" {
  provider = cloudflare.homelab
  zone_id = var.cloudflare_zone_id
  name    = "@"
  value   = hcloud_server.homelab.ipv4_address
  type    = "A"
  ttl     = 1
  proxied = true
}

resource "cloudflare_record" "vault" {
  provider = cloudflare.homelab
  zone_id = var.cloudflare_zone_id
  name    = "vault"
  value   = hcloud_server.homelab.ipv4_address
  type    = "A"
  ttl     = 300
  proxied = false
}

resource "cloudflare_record" "anki" {
  provider = cloudflare.homelab
  zone_id = var.cloudflare_zone_id
  name    = "anki"
  value   = hcloud_server.homelab.ipv4_address
  type    = "A"
  ttl     = 300
  proxied = false
}

resource "cloudflare_record" "anki_api" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "anki-api"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "links" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "links"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "leviosa" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "leviosa"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "ci" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "ci"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

# Atelier (Gary's back office and the Client portal). Not proxied, like the
# other subdomains: Caddy holds the certificate and sees the visitor's IP,
# which the app's login rate limit relies on.
resource "cloudflare_record" "atelier" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "atelier"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "releases" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "releases"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "secrets" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "secrets"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "grafana" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "grafana"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "errors" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "errors"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

# DNS only: the registry's Caddy site admits the cluo VPS by source IP, and
# image layers are too large for Cloudflare's proxy.
resource "cloudflare_record" "registry" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "registry"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

resource "cloudflare_record" "ingest" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "ingest"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}

# DNS only: RustDesk is not HTTP, so Cloudflare's proxy cannot carry it. No
# AAAA record: Docker would hide an IPv6 client's address and break hole
# punching.
resource "cloudflare_record" "rustdesk" {
  provider = cloudflare.homelab
  zone_id  = var.cloudflare_zone_id
  name     = "rustdesk"
  value    = hcloud_server.homelab.ipv4_address
  type     = "A"
  ttl      = 300
  proxied  = false
}
