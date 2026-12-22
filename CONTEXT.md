# Homelab Context

## Purpose

Personal infrastructure platform running on a single Hetzner VPS. Started as a
personal website host, now a growing set of self-hosted tools. The guiding
principle is full reproducibility: the entire stack can be torn down and
re-created with three commands (`make init`, `make setup`, `make deploy`).

---

## Glossary

### Homelab Stack
The set of services managed under `/opt/homelab/` via the main
`docker-compose.yml`. This is the authoritative boundary of "what the homelab
runs." New self-hosted services are always added here.

### Portfolio
Personal website at `henga.dev`. A containerized app (image: `henga/portfolio`)
displaying CV, projects, experiments and a blog, whose posts are Markdown built
into the image. Stateless — no persistent volume; the Docker image is the sole
source of truth.

### Vaultwarden
Self-hosted password manager at `vault.henga.dev`. Its data lives at
`/opt/homelab/data/vaultwarden` on the host and is backed up nightly. User
registrations are disabled — single-user instance.

**WebSocket sync:** since Vaultwarden 1.31.0, WebSocket notifications
(`/notifications/hub`) are served on the main HTTP port: Caddy's single
`reverse_proxy vaultwarden:80` upgrades them. There is no separate port
`3012` route any more; do not add one back.

### Caddy
Reverse proxy and TLS termination layer. Listens on ports 80/443 and routes
inbound traffic to backend containers over the `internal` Docker network.
Handles automatic HTTPS via Let's Encrypt. The `Caddyfile` is the
authoritative list of HTTP services and their subdomains; RustDesk, which is
not HTTP, is the one service that publishes its own ports.

### Backup
Nightly encrypted backup (03:00, cron inside the `vaultwarden-backup`
container, script `docker/backup/backup.sh`). Flow: the Vaultwarden, Anki,
Woodpecker and RustDesk data directories are `tar`'d (for Atelier, only its
`snapshot/` and `files/`, never the live database); the Infisical and
GlitchTip Postgres databases are `pg_dump`'d and gzipped — all then go
through GPG symmetric encryption (passphrase) → upload to S3, and are pruned
after 30 days by the script itself. A new service's name must be added to
the prune regex in `backup.sh`, or its backups are never pruned. The S3 bucket (`homelab-backups-henga-575`, eu-west-3) has
versioning, SSE-AES256, and a lifecycle
rule (90-day expiration on current objects as a safety net behind the
script's own pruning, 30-day expiration on noncurrent versions so deleted
objects don't linger — and cost money — indefinitely under versioning). A
dedicated IAM user (`homelab-vaultwarden-backup`) scoped to that bucket
handles credentials for every backup; it predates Infisical and keeps
its original name.

On a deploy, `deploy.yml` restores the latest backup from S3 into each of
the Vaultwarden, Anki, Woodpecker, RustDesk, Atelier and Infisical data
directories that is empty (Infisical's dump is piped into a freshly started
`infisical-db`; Atelier' snapshot is copied to `db/atelier.db`). GlitchTip has no restore automation: restore it by hand
(`zcat … | psql`).

### Infisical
Self-hosted secrets manager at `secrets.henga.dev` (image `infisical/infisical:latest`).
Backed by its own Postgres (`infisical-db`) and Redis with AOF persistence
(`infisical-redis`), both internal-only. Data lives at
`/opt/homelab/data/infisical-db` and `/opt/homelab/data/infisical-redis`.

**Bootstrap (manual, one-time, after first `make deploy`):** visit
`https://secrets.henga.dev` and create the first admin account through the
UI — Infisical has no non-interactive first-admin API, so this can't be
automated by Ansible (same constraint as Vaultwarden's admin panel and
Woodpecker's OAuth app setup). Once an org exists, create a Machine Identity
(Settings → Machine Identities) scoped to whichever projects other homelab
services need to read secrets from, using Universal Auth. Store the
resulting client ID/secret wherever the consuming service's own secrets
live — nothing in this repo consumes Infisical secrets yet, so there's no
integration to wire up until a specific service needs one.

### Observability
Monitoring for apps hosted elsewhere: Germinal (`germinalstudio.co`) and
Leviosa (`livio.leviosa.care`), each on its own Hetzner VPS. Remote servers
**push**: an Alloy agent on each sends metrics (and logs, for Germinal) to
`ingest.henga.dev` with a bearer token (`INGEST_TOKEN`). Caddy checks the token, then routes
`/api/v1/write` to VictoriaMetrics and `/loki/api/v1/push` to Loki. The
agent strips URL tokens and visitor IPs from logs before they leave the
remote server. Leviosa's agent pushes **metrics only**, no logs, and its
app sends nothing to GlitchTip: no client data of the osteopathy practice
may reach the homelab (`infra/ansible/roles/observability` in that repo).

- **VictoriaMetrics**: metrics, 30 days. It also scrapes the **blackbox
  exporter**, which checks Germinal's `/api/health` and Leviosa's `/healthz`
  (prod and staging) from outside, through Cloudflare, every 30 s.
- **Loki**: logs, 30 days.
- **Grafana** at `grafana.henga.dev`: dashboards, alert rules and the
  Telegram contact point, all provisioned from
  `docker/observability/grafana/`, one Grafana folder per app
  (`dashboards/<App>/`, the same name as its alert group's folder). UI edits
  to provisioned items are refused: change the files and redeploy. Login `admin` / `GRAFANA_ADMIN_PASSWORD`.
- **GlitchTip** at `errors.henga.dev`: Sentry-compatible error tracking
  (all-in-one, Postgres only, no Valkey). Its database is in the nightly
  backup; restore is manual (`zcat … | psql`, same as Infisical's dump).

Metrics, logs and Grafana state are named volumes and are **not** backed
up: they can be rebuilt, or the config is in this repo.

**Bootstrap (manual, one-time, right after the first deploy):** create the
GlitchTip account from the CLI, since self-signup stays open until a first
user exists:
`docker compose exec glitchtip ./manage.py createsuperuser`. Then create an
organization, a project per Germinal environment, and copy each DSN into
Infisical `germinal` → `<env>` → `/sentry` `SENTRY_DSN`.

### RustDesk
Self-hosted RustDesk server (OSS) at `rustdesk.henga.dev`, for remote
desktop between the user's own machines. `hbbs` (ID/rendezvous, 21115/tcp,
21116/tcp+udp) and `hbbr` (relay, 21117/tcp) publish their own ports: the
protocol is not HTTP, so neither Caddy nor Cloudflare's proxy can carry it.
The web client ports (21118/21119) stay closed. Its DNS record is A only (no
AAAA) and its firewall rules IPv4 only: on IPv6 Docker's proxy would hide
the client's address and break hole punching. Both containers sit on their
own `rustdesk` network, not `internal`.

**Key pair (do not rotate):** `id_ed25519` / `id_ed25519.pub` in
`/opt/homelab/data/rustdesk` are the server's identity; clients are set up
with the public key. hbbs generates them on first start and rejects clients
with another key by default; hbbr enforces the key only because it runs
with `-k _`. They are backed up nightly and restored by Ansible on a fresh
server; never regenerate or commit them.

**Relay name resolved at start:** hbbs resolves `rustdesk.henga.dev` once
when it starts and silently drops the relay if the name does not resolve,
so the DNS record must exist before the containers first start.

### Woodpecker CI
CI server at `ci.henga.dev` (GitHub OAuth, SQLite at
`/opt/homelab/data/woodpecker`, backed up nightly). The agent runs pipelines
on this host's Docker daemon, so builds share the VPS's RAM and disk; an
hourly cron in `deploy.yml` prunes the images they leave. Pipelines can
publish files to `/opt/homelab/data/releases`, which Caddy serves at
`releases.henga.dev`. It builds other projects; it does not deploy this
repo.

### Atelier
Gary's back office and Client portal at `atelier.henga.dev` (repo
`hengadev/missions`, SvelteKit + SQLite). Its image is in no registry:
`make deploy-atelier` builds it in the atelier repo (`make build`, which
runs that repo's checks), streams it over SSH into the server's Docker
(`docker save | docker load`), then runs the `atelier`-tagged tasks of
`deploy.yml` and recreates the container (`pull_policy: never`, so `docker
compose pull` skips it). On a new server, run it before `make deploy`, whose
`docker compose up` needs the image. Data in `/opt/homelab/data/atelier`,
owned by uid 65532 (distroless nonroot): `db/` live SQLite, `snapshot/`
nightly `VACUUM INTO` at 02:30 UTC (the only database copy backed up),
`files/` uploaded PDFs. `/api/*` (the portfolio's Lead intake, free Slots
and public booking, bearer `ATELIER_INTAKE_SECRET`) is called on the
internal network at `http://atelier:3000/api/…`; Caddy answers 404 for it
from outside. `/appel/<token>` (a Lead's booking page) and
`/agenda/<token>.ics` (Gary's calendar feed) are public.
The blackbox exporter probes `/healthz`; alerts in the Grafana folder
Atelier. Secrets: `ATELIER_*` in `.env`.

### Registry
Private OCI registry (Zot) at `registry.henga.dev` for cluo's images. Caddy
admits only the cluo VPS and this host; accounts are written by `deploy.yml`.
Images are rebuilt from source, so its data is not backed up. `make
deploy-registry` updates it alone.

### Deploy
The full service deployment cycle, run by hand with `make deploy` (no CI
deploys this repo). Runs the Ansible `deploy.yml` playbook, which restores
empty data directories from S3, syncs compose files and config, templates
the `.env`, pulls images, and starts containers. Terraform changes
(firewall, DNS) are applied separately, before the deploy that needs them.

---

## Infrastructure

| Layer | Tool | Responsibility |
|---|---|---|
| Provisioning | Terraform | Hetzner VPS, Cloudflare DNS, S3 bucket, IAM user |
| Configuration | Ansible (`setup.yml`) | Server hardening, Docker install, deploy user |
| Deployment | Ansible (`deploy.yml`) | Compose files, env vars, image pulls, container lifecycle |
| Runtime | Docker Compose | All service containers |

### VPS
- Provider: Hetzner Cloud
- Type: `cx23`, location `fsn1` (Falkenstein, Germany)
- OS: Ubuntu 22.04
- IP: `167.235.192.246` (since the cx23 migration; `49.12.79.39` was the old server)
- Access user: `deploy` (passwordless sudo, SSH key auth)
- Swap: 2 GB `/swapfile`, swappiness 10 (`setup.yml`), a safety net for the 4 GB of RAM

### Domain
- `henga.dev` — managed in Cloudflare, Terraform-provisioned DNS records
- Root (`henga.dev`) proxied through Cloudflare CDN → Portfolio
- Every subdomain (`atelier`, `vault`, `anki`, `anki-api`, `links`, `leviosa`, `ci`,
  `releases`, `secrets`, `grafana`, `errors`, `ingest`, `registry`,
  `rustdesk`) is an A record, DNS only (not proxied), to the VPS

### Docker Networks
- `internal` — bridge network shared by Caddy and every HTTP service;
  service-to-service communication, not exposed
- `rustdesk` — bridge network for `rustdesk-hbbs` and `rustdesk-hbbr` alone
- `proxy` — external network created by `deploy.yml`; Caddy is attached to
  it, but no homelab service uses it

---

## Services (Homelab Stack)

| Container | Image | Exposed at | Persistent data |
|---|---|---|---|
| `homelab-caddy` | `caddy:2-alpine` | `:80`, `:443` | `caddy_data`, `caddy_config` volumes |
| `homelab-vaultwarden` | `vaultwarden/server:latest` | `vault.henga.dev` | `/opt/homelab/data/vaultwarden` |
| `homelab-portfolio` | `henga/portfolio:latest` | `henga.dev` | none |
| `homelab-anki` | local build (`docker/anki/`, `anki` from pip) | `anki.henga.dev` | `/opt/homelab/data/anki` |
| `homelab-anki-api` | local build (`docker/anki-api/`) | `anki-api.henga.dev` | `/opt/homelab/data/anki` (shared with anki) |
| `homelab-backup` | `alpine:3.19` | — (internal cron) | reads Vaultwarden, Anki, Woodpecker, RustDesk and Atelier data read-only, dumps Infisical's and GlitchTip's Postgres |
| `homelab-atelier` | `atelier:latest` (loaded by `make deploy-atelier`) | `atelier.henga.dev` | `/opt/homelab/data/atelier` (snapshot + files, nightly backup) |
| `homelab-leviosa-demo` | `henga/leviosa:frontend-latest` | `leviosa.henga.dev` | none (mock data) |
| `homelab-woodpecker-server` | `woodpeckerci/woodpecker-server:v3` | `ci.henga.dev` | `/opt/homelab/data/woodpecker` |
| `homelab-woodpecker-agent` | `woodpeckerci/woodpecker-agent:v3` | — (internal) | none (uses the host's Docker socket) |
| `homelab-zot` | `ghcr.io/project-zot/zot-linux-amd64` | `registry.henga.dev` | `/opt/homelab/data/zot` (not backed up) |
| `homelab-infisical` | `infisical/infisical:latest` | `secrets.henga.dev` | none (state lives in infisical-db/infisical-redis) |
| `homelab-infisical-db` | `postgres:14-alpine` | — (internal) | `/opt/homelab/data/infisical-db` |
| `homelab-infisical-redis` | `redis:7-alpine` (AOF) | — (internal) | `/opt/homelab/data/infisical-redis` |
| `homelab-victoriametrics` | `victoriametrics/victoria-metrics` | via `ingest.henga.dev` (push) | `victoriametrics_data` volume (not backed up) |
| `homelab-blackbox-exporter` | `prom/blackbox-exporter` | — (internal) | none |
| `homelab-loki` | `grafana/loki` | via `ingest.henga.dev` (push) | `loki_data` volume (not backed up) |
| `homelab-grafana` | `grafana/grafana` | `grafana.henga.dev` | `grafana_data` volume (config provisioned from the repo) |
| `homelab-glitchtip` | `glitchtip/glitchtip` | `errors.henga.dev` | none (state in glitchtip-db) |
| `homelab-glitchtip-db` | `postgres:14-alpine` | — (internal) | `/opt/homelab/data/glitchtip-db` (nightly `pg_dump`) |
| `homelab-rustdesk-hbbs` | `rustdesk/rustdesk-server` | `rustdesk.henga.dev` 21115-21116/tcp, 21116/udp | `/opt/homelab/data/rustdesk` (key pair + peer DB, nightly backup) |
| `homelab-rustdesk-hbbr` | `rustdesk/rustdesk-server` | `rustdesk.henga.dev` 21117/tcp | `/opt/homelab/data/rustdesk` (shared with hbbs) |

---

## Conventions for Adding New Services

1. Add the service to `/home/henga/Documents/projects/homelab/docker/docker-compose.yml`
2. Add a Caddy block in `docker/Caddyfile` with a new subdomain of `henga.dev`
   (HTTP services only; a non-HTTP service like RustDesk publishes its own
   ports and gets a rule in `hcloud_firewall.homelab` instead)
3. Add a Cloudflare DNS record in `terraform/main.tf` pointing to the VPS IP
4. If the service needs secrets, add them to `ansible/templates/env.j2`
5. If the service is stateful, extend the backup strategy

---

## Operational Commands

```
make init     # Provision VPS + DNS (Terraform) — first time only
make setup    # Harden server, install Docker (Ansible setup.yml)
make deploy   # Deploy all services (Ansible deploy.yml)
make ssh      # SSH into server
make logs     # Stream Docker logs from server
make update   # Pull latest images and restart (without full Ansible run)
make deploy-portfolio   # Build, push and restart the portfolio
make reload-portfolio   # Pull latest portfolio image only
make rebuild-anki-api   # Rebuild and restart anki-api
make deploy-demos       # Pull latest demo image, restart leviosa-demo
make reload-woodpecker  # Copy the compose file, restart woodpecker-server alone
make deploy-registry    # Install or update the registry alone
make destroy  # Tear down all Terraform-managed infrastructure
```

`make init` applies with `-auto-approve` and rewrites the backup
credentials in `.env`: on the existing server, change infrastructure with
`terraform plan -out=<file>`, review, then `terraform apply <file>`.
