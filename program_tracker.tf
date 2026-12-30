# Application-owned infrastructure for https://github.com/mucsi96/program-tracker.

locals {
  program_tracker_app_hostname = "programs.${data.azurerm_key_vault_secret.dns_zone.value}"
}

module "program_tracker_postgres_schema" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_postgres_schema?ref=v-107"

  database = local.database
  schema   = "program_tracker"
}

module "program_tracker_app_base" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_app_base?ref=v-107"

  github_repository = "program-tracker"
  environment_name  = var.environment_name
  app_name          = "program-tracker"
  deployment_secrets = {
    client-storage-config = jsonencode(module.program_tracker_client_storage.deployment_config)
    forward-auth-config   = jsonencode(module.program_tracker_forward_auth.deployment_config)
  }
  azure_location         = var.azure_location
  tenant_id              = data.azurerm_client_config.current.tenant_id
  azure_subscription_id  = var.azure_subscription_id
  owner                  = local.owner
  twingate_service_key   = sensitive(module.setup_twingate_access.service_key)
  app_hostname           = local.program_tracker_app_hostname
  api_client_id          = module.setup_program_tracker_api.client_id
  api_client_secret      = module.setup_program_tracker_api.client_secret
  spa_client_id          = module.setup_program_tracker_web.client_id
  api_resource_object_id = module.setup_program_tracker_api.resource_object_id
  k8s_oidc_config        = sensitive(module.setup_cluster.k8s_oidc_config)
  client_log_url         = local.client_log_url
}

module "program_tracker_client_storage" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_static_website?ref=v-107"

  name                = "${var.environment_name}programsweb${substr(sha256(var.azure_subscription_id), 0, 8)}"
  resource_group_name = var.environment_name
  location            = var.azure_location
  deploy_principal_id = module.program_tracker_app_base.deploy_principal_id
  app_origin          = "https://${local.program_tracker_app_hostname}"
}

module "setup_program_tracker_api" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/register_api?ref=v-107"
  owner  = local.owner

  display_name = "Program Tracker API"
  roles        = ["readPrograms", "manageDevices", "manageAssignments", "manageMessages"]

  k8s_oidc_issuer_url           = module.setup_cluster.oidc_issuer_url
  k8s_service_account_namespace = "program-tracker"
  k8s_service_account_name      = "program-tracker-api-workload-identity"
}

module "setup_program_tracker_web" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/register_web?ref=v-107"
  owner  = local.owner

  display_name  = "Program Tracker Web"
  redirect_uris = ["https://${local.program_tracker_app_hostname}/oauth2/callback"]
  api_access = {
    application_id = module.setup_program_tracker_api.application_id
    client_id      = module.setup_program_tracker_api.client_id
    scope_id       = module.setup_program_tracker_api.scope_id
  }
}

module "program_tracker_forward_auth" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_app_forwardauth?ref=v-107"

  name                = "program-tracker"
  namespace           = module.program_tracker_app_base.namespace
  hostname            = local.program_tracker_app_hostname
  tenant_id           = data.azurerm_client_config.current.tenant_id
  client_id           = module.setup_program_tracker_web.client_id
  client_secret       = module.setup_program_tracker_web.client_secret
  api_client_id       = module.setup_program_tracker_api.client_id
  trusted_proxy_cidrs = nonsensitive(sensitive(local.app_forward_auth).trusted_proxy_cidrs)
  session_redis       = sensitive(local.app_forward_auth).session_redis
  gateway_parent_ref  = sensitive(local.app_forward_auth).gateway_parent_ref
  # The ZX Spectrum authenticates these routes with its own device token in the API.
  excluded_routes = [
    {
      path    = "/api/device/programs"
      method  = "GET"
      service = "program-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/device/programs"
      method  = "POST"
      service = "program-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/device/programs/favorite"
      method  = "PUT"
      service = "program-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/device/assignments"
      method  = "GET"
      service = "program-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/device/messages"
      method  = "GET"
      service = "program-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/device/messages/read"
      method  = "PUT"
      service = "program-tracker-server"
      port    = 8080
    }
  ]
}

# The Rust server needs a postgres:// URL, not the JDBC form the other apps use.
resource "azurerm_key_vault_secret" "program_tracker_db_url" {
  key_vault_id = module.program_tracker_app_base.key_vault_id
  name         = "db-url"
  value        = "postgres://${local.database.host}:${local.database.port}/${local.database.name}"
}

resource "azurerm_key_vault_secret" "program_tracker_db_username" {
  key_vault_id = module.program_tracker_app_base.key_vault_id
  name         = "db-username"
  value        = module.program_tracker_postgres_schema.credentials.username
}

resource "azurerm_key_vault_secret" "program_tracker_db_password" {
  key_vault_id = module.program_tracker_app_base.key_vault_id
  name         = "db-password"
  value        = module.program_tracker_postgres_schema.credentials.password
}
