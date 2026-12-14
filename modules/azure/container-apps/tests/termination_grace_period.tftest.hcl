# Run with: terraform test  (from modules/azure/container-apps)
#
# The runner container app gets the Container Apps maximum termination grace
# period of 600 seconds to drain in-flight pipeline tasks, instead of the
# 30-second default. Uses a mock provider, so no Azure credentials are needed.

mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000001"
      object_id       = "00000000-0000-0000-0000-000000000002"
      subscription_id = "00000000-0000-0000-0000-000000000003"
    }
  }
}

variables {
  name                   = "t"
  location               = "uksouth"
  resource_group_name    = "rg-test"
  random_string_salt     = "abc123"
  subnet_ids             = ["/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/apps"]
  account_id             = "12345"
  agent_id               = "00000000-0000-0000-0000-000000000004"
  client_id              = "client-id"
  client_secret          = "client-secret"
  matillion_cloud_region = "eu1"
}

run "runner_termination_grace_period" {
  command = plan

  assert {
    condition     = azurerm_container_app.app.template[0].termination_grace_period_seconds == 600
    error_message = "Runner container app must set termination_grace_period_seconds to the Container Apps maximum of 600 seconds."
  }
}
