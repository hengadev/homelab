.PHONY: help init setup deploy update destroy ssh logs generate-tfvars generate-inventory deploy-portfolio reload-portfolio rebuild-anki-api deploy-demos deploy-registry reload-woodpecker deploy-atelier unlock

include .env
export

SERVER_IP    := $(shell cd terraform && terraform output -raw server_ip 2>/dev/null)
PORTFOLIO_DIR ?= $(HOME)/Documents/projects/portfolio
ATELIER_DIR  ?= $(HOME)/Documents/projects/atelier

ANSIBLE_VARS = -e domain=$(DOMAIN) \
               -e admin_token=$(ADMIN_TOKEN) \
               -e admin_email=$(ADMIN_EMAIL) \
               -e backup_aws_access_key_id=$(BACKUP_AWS_ACCESS_KEY_ID) \
               -e backup_aws_secret_access_key=$(BACKUP_AWS_SECRET_ACCESS_KEY) \
               -e aws_default_region=$(AWS_DEFAULT_REGION) \
               -e backup_s3_bucket=$(BACKUP_S3_BUCKET) \
               -e backup_passphrase=$(BACKUP_PASSPHRASE) \
               -e github_username=$(GITHUB_USERNAME) \
	               -e anki_username=$(ANKI_USERNAME) \
	               -e anki_password=$(ANKI_PASSWORD) \
	               -e anki_api_key=$(ANKI_API_KEY) \
               -e leviosa_demo_admin_email=$(LEVIOSA_DEMO_ADMIN_EMAIL) \
               -e leviosa_demo_admin_password=$(LEVIOSA_DEMO_ADMIN_PASSWORD) \
               -e leviosa_demo_partner_email=$(LEVIOSA_DEMO_PARTNER_EMAIL) \
               -e leviosa_demo_partner_password=$(LEVIOSA_DEMO_PARTNER_PASSWORD) \
               -e leviosa_demo_client_email=$(LEVIOSA_DEMO_CLIENT_EMAIL) \
               -e leviosa_demo_client_password=$(LEVIOSA_DEMO_CLIENT_PASSWORD) \
               -e woodpecker_admin=$(WOODPECKER_ADMIN) \
               -e woodpecker_github_client=$(WOODPECKER_GITHUB_CLIENT) \
               -e woodpecker_github_secret=$(WOODPECKER_GITHUB_SECRET) \
               -e woodpecker_agent_secret=$(WOODPECKER_AGENT_SECRET) \
               -e infisical_db_password=$(INFISICAL_DB_PASSWORD) \
               -e infisical_encryption_key=$(INFISICAL_ENCRYPTION_KEY) \
               -e infisical_auth_secret=$(INFISICAL_AUTH_SECRET) \
               -e grafana_admin_password=$(GRAFANA_ADMIN_PASSWORD) \
               -e telegram_bot_token=$(TELEGRAM_BOT_TOKEN) \
               -e telegram_chat_id=$(TELEGRAM_CHAT_ID) \
               -e ingest_token=$(INGEST_TOKEN) \
               -e glitchtip_db_password=$(GLITCHTIP_DB_PASSWORD) \
               -e glitchtip_secret_key=$(GLITCHTIP_SECRET_KEY) \
               -e registry_ci_password=$(REGISTRY_CI_PASSWORD) \
               -e registry_vps_password=$(REGISTRY_VPS_PASSWORD) \
               -e atelier_admin_setup_token=$(ATELIER_ADMIN_SETUP_TOKEN) \
               -e atelier_intake_secret=$(ATELIER_INTAKE_SECRET) \
               -e atelier_smtp_user=$(ATELIER_SMTP_USER) \
               -e atelier_smtp_password=$(ATELIER_SMTP_PASSWORD) \
               -e atelier_smtp_from=$(ATELIER_SMTP_FROM) \
               -e 'atelier_smtp_from_name=$(ATELIER_SMTP_FROM_NAME)' \
               -e atelier_smtp_reply_to=$(ATELIER_SMTP_REPLY_TO) \
               -e atelier_smtp_bcc=$(ATELIER_SMTP_BCC) \
               -e atelier_vapid_public_key=$(ATELIER_VAPID_PUBLIC_KEY) \
               -e atelier_vapid_private_key=$(ATELIER_VAPID_PRIVATE_KEY) \
               -e atelier_vapid_subject=$(ATELIER_VAPID_SUBJECT) \
               -e atelier_invite_email=$(INVITE_EMAIL) \
               -e atelier_totp_encryption_key=$(ATELIER_TOTP_ENCRYPTION_KEY)

# One SSH agent for this Makefile, so there is no `eval $(ssh-agent)` to
# remember: `unlock` starts it and asks the key's passphrase, at most once an
# hour. Ansible has no terminal to ask for it itself.
SSH_AUTH_SOCK := $(or $(XDG_RUNTIME_DIR),$(HOME)/.ssh)/homelab-agent.sock

# SSH_PUBLIC_KEY contains spaces so it must be passed via a vars file, not -e
ANSIBLE_SSH_VARS_FILE := /tmp/homelab_ssh_vars.yml

define write-ssh-vars
	@printf 'ssh_public_key: %s\n' "$${SSH_PUBLIC_KEY}" > $(ANSIBLE_SSH_VARS_FILE)
endef

help: ## Show this help message
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

generate-tfvars: ## Generate terraform.tfvars from .env
	@echo "hcloud_token = \"$(HCLOUD_TOKEN)\"" > terraform/terraform.tfvars
	@echo "cloudflare_api_token = \"$(CLOUDFLARE_API_TOKEN)\"" >> terraform/terraform.tfvars
	@echo "cloudflare_zone_id = \"$(CLOUDFLARE_ZONE_ID)\"" >> terraform/terraform.tfvars
	@echo "domain = \"$(DOMAIN)\"" >> terraform/terraform.tfvars
	@echo "ssh_public_key = \"$(SSH_PUBLIC_KEY)\"" >> terraform/terraform.tfvars
	@echo "ssh_private_key_path = \"$(SSH_PRIVATE_KEY_PATH)\"" >> terraform/terraform.tfvars
	@echo "backup_s3_bucket     = \"$(BACKUP_S3_BUCKET)\"" >> terraform/terraform.tfvars
	@echo "aws_region           = \"$(AWS_DEFAULT_REGION)\"" >> terraform/terraform.tfvars
	@chmod 600 terraform/terraform.tfvars

generate-inventory: ## Generate Ansible inventory from Terraform output
	@mkdir -p ansible/inventory
	@echo "all:" > ansible/inventory/hosts.yml
	@echo "  hosts:" >> ansible/inventory/hosts.yml
	@echo "    homelab:" >> ansible/inventory/hosts.yml
	@echo "      ansible_host: $(SERVER_IP)" >> ansible/inventory/hosts.yml
	@echo "      ansible_user: deploy" >> ansible/inventory/hosts.yml
	@echo "      ansible_ssh_private_key_file: $(SSH_PRIVATE_KEY_PATH)" >> ansible/inventory/hosts.yml
	@echo "      ansible_ssh_common_args: '-o StrictHostKeyChecking=accept-new'" >> ansible/inventory/hosts.yml

setup deploy deploy-portfolio reload-portfolio update ssh logs rebuild-anki-api deploy-demos reload-woodpecker deploy-registry deploy-atelier: unlock

unlock: ## Unlock the server's SSH key for an hour (runs by itself before the others)
	@ssh-add -l >/dev/null 2>&1; [ $$? -ne 2 ] || { rm -f "$(SSH_AUTH_SOCK)"; ssh-agent -a "$(SSH_AUTH_SOCK)" -t 1h >/dev/null; }
	@ssh-add -l >/dev/null 2>&1 || ssh-add $(SSH_PRIVATE_KEY_PATH)

init: generate-tfvars ## Provision infrastructure (first time)
	@echo "Initializing Terraform..."
	@cd terraform && terraform init
	@echo "Planning Terraform changes..."
	@cd terraform && terraform plan
	@echo "Applying Terraform configuration..."
	@cd terraform && terraform apply -auto-approve
	@$(MAKE) generate-inventory
	@echo "Injecting generated backup IAM credentials into .env..."
	@KEY_ID=$$(cd terraform && terraform output -raw backup_iam_access_key_id) && \
	 SECRET=$$(cd terraform && terraform output -raw backup_iam_secret_access_key) && \
	 sed -i "s|^BACKUP_AWS_ACCESS_KEY_ID=.*|BACKUP_AWS_ACCESS_KEY_ID=$$KEY_ID|" .env && \
	 sed -i "s|^BACKUP_AWS_SECRET_ACCESS_KEY=.*|BACKUP_AWS_SECRET_ACCESS_KEY=$$SECRET|" .env
	@echo "Waiting for server to be ready..."
	@sleep 30
	@echo "Infrastructure provisioned. Run 'make setup' to configure the server."

setup: generate-inventory ## Configure server with Ansible
	@echo "Running setup playbook..."
	$(write-ssh-vars)
	@ansible-playbook -i ansible/inventory/hosts.yml ansible/setup.yml $(ANSIBLE_VARS) --extra-vars @$(ANSIBLE_SSH_VARS_FILE)
	@rm -f $(ANSIBLE_SSH_VARS_FILE)

deploy: generate-inventory ## Deploy Docker services
	@echo "Running deploy playbook..."
	$(write-ssh-vars)
	@ansible-playbook -i ansible/inventory/hosts.yml ansible/deploy.yml $(ANSIBLE_VARS) --extra-vars @$(ANSIBLE_SSH_VARS_FILE)
	@rm -f $(ANSIBLE_SSH_VARS_FILE)

deploy-portfolio: ## Build, push, and restart the portfolio container
	@$(MAKE) -C $(PORTFOLIO_DIR) ship
	@scp -i $(SSH_PRIVATE_KEY_PATH) docker/docker-compose.yml deploy@$(SERVER_IP):/opt/homelab/docker-compose.yml
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose pull portfolio && docker compose up -d --no-deps portfolio"

reload-portfolio: ## Pull latest portfolio image and restart the container (skip build)
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose pull portfolio && docker compose up -d --no-deps portfolio"

update: ## Update Docker services on server
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose pull && docker compose up -d"

destroy: generate-tfvars ## Destroy all infrastructure
	@echo "WARNING: This will destroy all infrastructure!"
	@bash -c 'read -p "Are you sure? [y/N] " -n 1 -r; \
	echo; \
	if [[ $$REPLY =~ ^[Yy]$$ ]]; then \
		cd terraform && terraform destroy; \
	fi'

ssh: ## SSH into the server
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP)

logs: ## View Docker logs
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose logs -f"

rebuild-anki-api: ## Rebuild and restart the anki-api container on the server
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose build anki-api && docker compose up -d --no-deps anki-api"

deploy-demos: ## Pull latest demo images and restart leviosa-demo
	@scp -i $(SSH_PRIVATE_KEY_PATH) docker/docker-compose.yml deploy@$(SERVER_IP):/opt/homelab/docker-compose.yml
	@scp -i $(SSH_PRIVATE_KEY_PATH) docker/Caddyfile deploy@$(SERVER_IP):/opt/homelab/Caddyfile
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose pull leviosa-demo && docker compose up -d --no-deps leviosa-demo && docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile"

reload-woodpecker: ## Copy the compose file and restart the Woodpecker server alone
	@scp -i $(SSH_PRIVATE_KEY_PATH) docker/docker-compose.yml deploy@$(SERVER_IP):/opt/homelab/docker-compose.yml
	@ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "cd /opt/homelab && docker compose up -d --no-deps woodpecker-server"

deploy-registry: generate-inventory ## Install or update the registry (registry.henga.dev) alone
	$(write-ssh-vars)
	@ansible-playbook -i ansible/inventory/hosts.yml ansible/deploy.yml --tags registry $(ANSIBLE_VARS) --extra-vars @$(ANSIBLE_SSH_VARS_FILE)
	@rm -f $(ANSIBLE_SSH_VARS_FILE)

# Atelier' image is in no registry: built here (`make build` in the atelier
# repo runs its checks first), streamed to the server's Docker over SSH, then
# the `atelier` tasks of deploy.yml sync config and .env, restore an empty
# data directory from S3 and recreate the container. On a new server, run it
# before `make deploy`, whose `docker compose up` needs the image present.
deploy-atelier: generate-inventory ## Build the Atelier image, load it on the server and restart Atelier
	@$(MAKE) -C $(ATELIER_DIR) build
	@docker save atelier:latest | gzip | ssh -i $(SSH_PRIVATE_KEY_PATH) deploy@$(SERVER_IP) "gunzip | docker load"
	$(write-ssh-vars)
	@ansible-playbook -i ansible/inventory/hosts.yml ansible/deploy.yml --tags atelier $(ANSIBLE_VARS) --extra-vars @$(ANSIBLE_SSH_VARS_FILE)
	@rm -f $(ANSIBLE_SSH_VARS_FILE)
