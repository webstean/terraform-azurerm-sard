
resource "azurerm_dns_a_record" "aca" { ## establish domain ownership
  name                = "*"             ## ".${azurerm_dns_zone.aca.name}"
  resource_group_name = module.environment_resource_group.resource.name
  zone_name           = azurerm_dns_zone.aca.name
  records = [
    azurerm_container_app_environment.this.static_ip_address,
  ]
  ttl  = 300
  tags = { for key, value in module.environment_resource_group.resource.tags : key => value if lower(key) != "created" }
}
resource "azurerm_dns_txt_record" "aca" { ## establish domain ownership
  name                = "asuid"
  zone_name           = azurerm_dns_zone.aca.name
  resource_group_name = module.environment_resource_group.resource.name
  record {
    value = azurerm_container_app_environment.this.custom_domain_verification_id
  }
  ttl  = 300
  tags = { for key, value in module.environment_resource_group.resource.tags : key => value if lower(key) != "created" }
  depends_on = [
    azurerm_dns_a_record.aca,
    azurerm_dns_zone.aca,
    azurerm_container_app_environment.this,
    azurerm_dns_caa_record.aca_allowed_certs,
  ]
}
/*
resource "azurerm_container_app_environment_certificate" "this" {
  name                         = "${lower(local.ingress_custom_aca)}-certificate"
  container_app_environment_id = azurerm_container_app_environment.this.id

  certificate_key_vault { ## letsencrypt wildcard certificate for aca
    identity            = azurerm_user_assigned_identity.environment.id
    key_vault_secret_id = azurerm_key_vault_certificate.letsencrypt-aca.versionless_secret_id
  }
  depends_on = [
    azurerm_key_vault_certificate.letsencrypt-aca,
    azurerm_dns_caa_record.aca_allowed_certs,
    azurerm_dns_a_record.aca,
    azurerm_dns_txt_record.aca,
    azurerm_dns_ns_record.aca,
    azurerm_container_app_environment.this,
    # The telemetry update reprovisions the environment, blocking certificate creation.
    azapi_update_resource.aca_env_otel
  ]
  lifecycle {
    create_before_destroy = true
  }
}
*/

/*
resource "azapi_update_resource" "aca_custom_domain_binding" {
  type        = "Microsoft.App/containerApps@2024-03-01"
  #type        = "Microsoft.App/managedEnvironments@2022-03-01"
  resource_id = azurerm_container_app_environment.this.id

  body = {
    properties = {
      configuration = {
        ingress = {
          customDomains = [
            {
              name          = {}
              certificateId = azurerm_container_app_environment_certificate.this.id
              bindingType   = "SniEnabled"
            }
          ]
        }
      }
    }
  }
  depends_on = [
    azurerm_key_vault_certificate.letsencrypt-aca,
    azurerm_dns_caa_record.aca_allowed_certs,
    azurerm_dns_a_record.aca,
    azurerm_dns_txt_record.aca,
    azurerm_dns_ns_record.aca,
    azurerm_container_app_environment.this
    azurerm_container_app_environment_certificate.this,
  ]
}

output "aca_certificate_subject_name" {
  description = "The subject name of the Container App Environment."
  sensitive   = false
  value       = azurerm_container_app_environment_certificate.this.subject_name
}
*/

## create wildcard certificate for aca
resource "acme_certificate" "aca_wildcard" {
  account_key_pem = acme_registration.this.account_key_pem
  profile         = "tlsserver" ## classic, tlsserver, shortlived
  common_name     = azurerm_dns_zone.aca.name
  subject_alternative_names = [
    "*.${azurerm_dns_zone.aca.name}" ## wildcard SAN - DNS-01 challenge is mandatory for wildcards
  ]
  min_days_remaining            = local.min_days_remaining
  revoke_certificate_on_destroy = true
  dns_challenge {
    provider = "azuredns"
    config = {
      AZURE_AUTH_METHOD     = var.letsencrypt_dns_auth_method ## oidc or env
      AZURE_TENANT_ID       = data.azurerm_client_config.current.tenant_id
      AZURE_CLIENT_ID       = data.azurerm_client_config.current.client_id
      AZURE_SUBSCRIPTION_ID = data.azurerm_client_config.current.subscription_id
      AZURE_RESOURCE_GROUP  = module.environment_resource_group.resource.name
      AZURE_ZONE_NAME       = azurerm_dns_zone.aca.name
      AZURE_CLIENT_SECRET   = var.letsencrypt_dns_auth_method == "env" ? var.custom_dns_azure_client_secret : ""
      AZURE_TTL             = 300
    }
  }
  depends_on = [
    azurerm_dns_a_record.aca,
    azurerm_dns_txt_record.aca,
    azurerm_dns_zone.aca,
    azurerm_dns_ns_record.aca
  ]
}

## write/update certificate in KeyVault so you can use it in other services
resource "azurerm_key_vault_certificate" "letsencrypt-aca" {
  name         = "cert-wildcard-${replace(lower(acme_certificate.aca_wildcard.certificate_domain), "/[^a-z0-9-]/", "-")}"
  key_vault_id = module.cert_keyvault.resource_id

  certificate {
    contents = acme_certificate.aca_wildcard.certificate_p12
  }
}
## azurerm_key_vault_certificate.letsencrypt-aca.certificate_data_base64

resource "azurerm_storage_share" "containerappenv_logs" {
  name               = "logs-${local.aca_env_name}"
  storage_account_id = azurerm_storage_account.this.id
  quota              = 5
  enabled_protocol   = "SMB"
}
resource "azurerm_storage_share" "containerappenv_shared" {
  name               = "shared-${local.aca_env_name}"
  storage_account_id = azurerm_storage_account.this.id
  quota              = 5
  enabled_protocol   = "SMB"
}

## This costs money, because of the underlying Load Balancer that will be deployed
resource "azurerm_container_app_environment" "this" {
  name                = local.aca_env_name_location
  resource_group_name = module.environment_resource_group.resource.name
  location            = module.environment_resource_group.resource.location

  logs_destination = "azure-monitor"
  #log_analytics_workspace_id = module.log_analytics_workspace.resource_id
  #dapr_application_insights_connection_string = module.log_analytics_workspace.connection_string

  public_network_access          = tobool(var.deploy_private_endpoints) ? "Disabled" : "Enabled"
  internal_load_balancer_enabled = tobool(var.deploy_private_endpoints) ? true : false

  ## Provided subnet must have a size of at least /23
  infrastructure_subnet_id = module.containerappenv_subnet.resource_id
  zone_redundancy_enabled  = (tobool(var.data_pii) || tobool(var.data_phi)) ? true : false
  ##multual_tls_enabled = false

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.environment.id]
  }

  workload_profile {
    ## A Consumption type must have a name of Consumption and an environment may only have one Consumption Workload Profile.
    name                  = "Consumption"
    workload_profile_type = "Consumption"
    maximum_count         = 6
    minimum_count         = 0
  }

  /*
  ## provider bug: https://github.com/hashicorp/terraform-provider-azurerm/issues/31763
  dynamic "workload_profile" {
    for_each = var.aca_consumption_gpu_enabled ? [1] : []

    content {
      name                  = "ConsumptionGpu"
      workload_profile_type = var.aca_consumption_gpu_profile_type
      maximum_count         = var.aca_consumption_gpu_max_count
      #minimum_count         = var.aca_consumption_gpu_min_count
    }
  }
*/

  tags = { for key, value in module.environment_resource_group.resource.tags : key => value if lower(key) != "created" }
}

resource "azapi_update_resource" "aca_env_otel" {
  type      = "Microsoft.App/managedEnvironments@2024-10-02-preview"
  name      = azurerm_container_app_environment.this.name
  parent_id = module.environment_resource_group.resource_id

  body = {
    properties = {
      appInsightsConfiguration = {
        connectionString = module.application_insights.connection_string
      }

      # This is normal ACA stdout/stderr logging.
      appLogsConfiguration = {
        #destination = "azure-monitor" ## 'azure-monitor', 'log-analytics' or 'none'
        destination = "log-analytics"
        logAnalyticsConfiguration = {
          customerId = module.log_analytics_workspace.resource.workspace_id
          sharedKey  = module.log_analytics_workspace.resource.primary_shared_key
        }
      }

      # This is the managed OpenTelemetry routing.
      openTelemetryConfiguration = {
        tracesConfiguration = {
          destinations = ["appInsights"]
          includeDapr  = false ##tobool(var.enable_dapr)
        }

        logsConfiguration = {
          destinations = ["appInsights"]
        }

        # Do not send metrics to appInsights.
        # Application Insights endpoint supports logs + traces, not metrics.
        metricsConfiguration = {
          destinations = []
        }
      }
    }
    response_export_values = ["*"]
  }

  depends_on = [
    azurerm_container_app_environment.this,
    module.application_insights,
    module.log_analytics_workspace,
    module.environment_resource_group
  ]
}

/*
## unbelievably this cost money!
resource "azapi_resource" "aca_env_maintenance_default" {
  type      = "Microsoft.App/managedEnvironments/maintenanceConfigurations@2025-07-01"
  name      = "default"
  parent_id = azurerm_container_app_environment.this.id

  body = {
    properties = {
      scheduledEntries = [
        {
          weekDay       = "Sunday"
          startHourUtc  = 12
          durationHours = 9
        }
      ]
    }
  }

  response_export_values = ["*"]

  depends_on = [
    azurerm_container_app_environment.this
  ]
}
*/

resource "azurerm_role_assignment" "aspire_dotnet_dashboard_access" {
  scope                = azurerm_container_app_environment.this.id
  role_definition_name = "Contributor" # or a custom role scoped to Microsoft.App/managedEnvironments/write
  principal_id         = var.owner_entra_object_id
}


## The dashboard should be found here:
## https://<DOTNET_COMPONENT_NAME>.ext.<CLUSTER_NAME>.<REGION>.azurecontainerapps.io
## https://www.ssllabs.com/ssltest/analyze.html?d=helloworld.app.sard.webstean.com

/*
resource "azurerm_monitor_diagnostic_setting" "containerappenv1" {
  name                       = "Logs-Metrics-and-Audit-${azurerm_container_app_environment.this.name}-to-Azure-Monitor"
  target_resource_id         = azurerm_container_app_environment.this.id
  log_analytics_workspace_id = module.log_analytics_workspace.resource_id

  enabled_log {
    category_group = "allLogs"
  }
  enabled_log {
    category_group = "audit"
  }
  enabled_metric {
    category = "AllMetrics"
  }
}
*/

## https://learn.microsoft.com/en-us/troubleshoot/azure/azure-kubernetes/storage/mountoptions-settings-azure-files

resource "azurerm_container_app_environment_storage" "logs" {
  name                         = "logs"
  container_app_environment_id = azurerm_container_app_environment.this.id
  account_name                 = azurerm_storage_account.this.name
  share_name                   = azurerm_storage_share.containerappenv_logs.name
  access_key                   = azurerm_storage_account.this.primary_access_key
  access_mode                  = "ReadWrite"
  #nfs_server_url               = azurerm_storage_account.this.primary_file_endpoint
}
resource "azurerm_container_app_environment_storage" "shared" {
  name                         = "shared"
  container_app_environment_id = azurerm_container_app_environment.this.id
  account_name                 = azurerm_storage_account.this.name
  share_name                   = azurerm_storage_share.containerappenv_shared.name
  access_key                   = azurerm_storage_account.this.primary_access_key
  access_mode                  = "ReadWrite"
  #nfs_server_url               = azurerm_storage_account.this.primary_file_endpoint
}

/*
resource "azurerm_app_service_connection" "aca_storage" {
  name           = "${azurerm_container_app_environment.this.name}-to-${azurerm_storage_account.this.name}"
  app_service_id = azurerm_container_app_environment.this.id
  ## Possible target resources are Postgres, PostgresFlexible, Mysql, Sql, Redis, RedisEnterprise, CosmosCassandra, CosmosGremlin,
  ## CosmosMongo, CosmosSql, CosmosTable, StorageBlob, StorageQueue, StorageFile, StorageTable, AppConfig, EventHub, ServiceBus,
  ## SignalR, WebPubSub, ConfluentKafka
  target_resource_id = azurerm_storage_account.this.id
  authentication {
    type      = "userAssignedIdentity"
    client_id = azurerm_user_assigned_identity.environment.client_id
  }
}
*/

output "aca_env_id" {
  description = "The ID of the Container App Environment."
  sensitive   = false
  value       = azurerm_container_app_environment.this.id
}

output "aca_env_default_domain" {
  description = "The default domain of the Container App Environment."
  sensitive   = false
  value       = azurerm_container_app_environment.this.default_domain
}

output "aca_env_static_ip_address" {
  description = "The static IP address of the Container App Environment."
  sensitive   = false
  value       = azurerm_container_app_environment.this.static_ip_address
}

output "aca_env_custom_domain_verification_id" {
  description = "The custom domain verification ID of the Container App Environment."
  sensitive   = false
  value       = azurerm_container_app_environment.this.custom_domain_verification_id
}

output "aca_portal_url" {
  description = "The portal URL of the Container App Environment."
  sensitive   = false
  value       = "https://containerapps.azure.com/"
}

