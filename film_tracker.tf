# Application-owned infrastructure for https://github.com/mucsi96/film-tracker.

locals {
  film_tracker_app_hostname = "film.${data.azurerm_key_vault_secret.dns_zone.value}"
}

# Both keys are stored by hand in the platform Key Vault before applying.
data "azurerm_key_vault_secret" "film_tracker_tmdb_api_key" {
  key_vault_id = data.azurerm_key_vault.kv.id
  name         = "film-tracker-tmdb-api-key"
}

data "azurerm_key_vault_secret" "film_tracker_openai_api_key" {
  key_vault_id = data.azurerm_key_vault.kv.id
  name         = "film-tracker-openai-api-key"
}

module "film_tracker_postgres_schema" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_postgres_schema?ref=v-107"

  database = local.database
  schema   = "film_tracker"
}

module "film_tracker_app_base" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_app_base?ref=v-107"

  github_repository = "film-tracker"
  environment_name  = var.environment_name
  app_name          = "film-tracker"
  app_secrets = {
    tmdb-api-key   = sensitive(data.azurerm_key_vault_secret.film_tracker_tmdb_api_key.value)
    openai-api-key = sensitive(data.azurerm_key_vault_secret.film_tracker_openai_api_key.value)
  }
  deployment_secrets = {
    client-storage-config = jsonencode(module.film_tracker_client_storage.deployment_config)
    forward-auth-config   = jsonencode(module.film_tracker_forward_auth.deployment_config)
  }
  azure_location         = var.azure_location
  tenant_id              = data.azurerm_client_config.current.tenant_id
  azure_subscription_id  = var.azure_subscription_id
  owner                  = local.owner
  twingate_service_key   = sensitive(module.setup_twingate_access.service_key)
  app_hostname           = local.film_tracker_app_hostname
  api_client_id          = module.setup_film_tracker_api.client_id
  api_client_secret      = module.setup_film_tracker_api.client_secret
  spa_client_id          = module.setup_film_tracker_web.client_id
  api_resource_object_id = module.setup_film_tracker_api.resource_object_id
  k8s_oidc_config        = sensitive(module.setup_cluster.k8s_oidc_config)
  client_log_url         = local.client_log_url
}

module "film_tracker_client_storage" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_static_website?ref=v-107"

  name                = "${var.environment_name}filmweb${substr(sha256(var.azure_subscription_id), 0, 8)}"
  resource_group_name = var.environment_name
  location            = var.azure_location
  deploy_principal_id = module.film_tracker_app_base.deploy_principal_id
  app_origin          = "https://${local.film_tracker_app_hostname}"
}

module "setup_film_tracker_api" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/register_api?ref=v-107"
  owner  = local.owner

  display_name = "Film Tracker API"
  roles        = ["readFilms", "manageExtensionKeys"]

  k8s_oidc_issuer_url           = module.setup_cluster.oidc_issuer_url
  k8s_service_account_namespace = "film-tracker"
  k8s_service_account_name      = "film-tracker-api-workload-identity"
}

module "setup_film_tracker_web" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/register_web?ref=v-107"
  owner  = local.owner

  display_name  = "Film Tracker Web"
  redirect_uris = ["https://${local.film_tracker_app_hostname}/oauth2/callback"]
  api_access = {
    application_id = module.setup_film_tracker_api.application_id
    client_id      = module.setup_film_tracker_api.client_id
    scope_id       = module.setup_film_tracker_api.scope_id
  }
}

module "film_tracker_forward_auth" {
  source = "git::https://github.com/mucsi96/k8s-modules.git//modules/setup_app_forwardauth?ref=v-107"

  name                = "film-tracker"
  namespace           = module.film_tracker_app_base.namespace
  hostname            = local.film_tracker_app_hostname
  tenant_id           = data.azurerm_client_config.current.tenant_id
  client_id           = module.setup_film_tracker_web.client_id
  client_secret       = module.setup_film_tracker_web.client_secret
  api_client_id       = module.setup_film_tracker_api.client_id
  trusted_proxy_cidrs = nonsensitive(sensitive(local.app_forward_auth).trusted_proxy_cidrs)
  session_redis       = sensitive(local.app_forward_auth).session_redis
  gateway_parent_ref  = sensitive(local.app_forward_auth).gateway_parent_ref
  # The browser extension authenticates these routes with its own key in the API.
  excluded_routes = [
    {
      path    = "/api/extension/films"
      method  = "POST"
      service = "film-tracker-server"
      port    = 8080
    },
    {
      path    = "/api/extension/films"
      method  = "GET"
      service = "film-tracker-server"
      port    = 8080
    }
  ]
}

# The Rust server needs a postgres:// URL, not the JDBC form the other apps use.
resource "azurerm_key_vault_secret" "film_tracker_db_url" {
  key_vault_id = module.film_tracker_app_base.key_vault_id
  name         = "db-url"
  value        = "postgres://${local.database.host}:${local.database.port}/${local.database.name}"
}

resource "azurerm_key_vault_secret" "film_tracker_db_username" {
  key_vault_id = module.film_tracker_app_base.key_vault_id
  name         = "db-username"
  value        = module.film_tracker_postgres_schema.credentials.username
}

resource "azurerm_key_vault_secret" "film_tracker_db_password" {
  key_vault_id = module.film_tracker_app_base.key_vault_id
  name         = "db-password"
  value        = module.film_tracker_postgres_schema.credentials.password
}

# The API and the backup app run as UID 65532, and fsGroup does not apply to
# hostPath, so the node folder is created and owned by 65532:65532 up front.
resource "kubernetes_job_v1" "film_tracker_storage_owner" {
  metadata {
    name      = "film-tracker-storage-owner"
    namespace = module.film_tracker_app_base.namespace
  }

  spec {
    backoff_limit = 2

    template {
      metadata {}

      spec {
        restart_policy = "Never"

        container {
          name    = "chown"
          image   = "busybox:1.37"
          command = ["chown", "65532:65532", "/storage"]

          volume_mount {
            name       = "storage"
            mount_path = "/storage"
          }
        }

        volume {
          name = "storage"
          host_path {
            path = "/data/film-tracker"
            type = "DirectoryOrCreate"
          }
        }
      }
    }
  }

  wait_for_completion = true
}

resource "kubernetes_persistent_volume_v1" "film_tracker_app_pv" {
  metadata {
    name = "film-tracker-app"
  }

  spec {
    storage_class_name = ""
    access_modes       = ["ReadWriteOnce"]
    capacity = {
      storage = "5Gi"
    }
    persistent_volume_reclaim_policy = "Retain"
    persistent_volume_source {
      host_path {
        path = "/data/film-tracker"
      }
    }
  }

  depends_on = [kubernetes_job_v1.film_tracker_storage_owner]
}

resource "kubernetes_persistent_volume_v1" "film_tracker_backup_pv" {
  metadata {
    name = "film-tracker-backup"
  }

  spec {
    storage_class_name = ""
    access_modes       = ["ReadWriteOnce"]
    capacity = {
      storage = "5Gi"
    }
    persistent_volume_reclaim_policy = "Retain"
    persistent_volume_source {
      host_path {
        path = "/data/film-tracker"
      }
    }
  }

  depends_on = [kubernetes_job_v1.film_tracker_storage_owner]
}
