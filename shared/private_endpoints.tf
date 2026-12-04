# Private endpoints of the environment's services (OneK8s design sections 2.4 and 3.1; backlog item 3): the
# platform vault, every zone vault, the container registry (Premium only, which Azure requires for it: prd's, D62), the
# agents' Foundry resource and the Terraform state account, in the environment network's shared private endpoint
# subnet (the design's snet-shared-pe of the backend spoke), registered in the landing zone's private link DNS
# zones in the hub. The cells and the management network - the labfw VPN's clients among them, the GitHub-hosted
# runners too - resolve the services through the hub firewall's DNS proxy, which answers from those zones: the
# private address. With `hub`, the environment network is peered with the hub, so the firewall reaches the
# endpoints.
#
# private_endpoints.public_network_access = false (the user's ask, 2026-10-15: no public endpoints) then turns the
# services' public network access off - the vaults, the registry, Foundry, the state account and the environment's
# Log Analytics workspace (whose private path is the landing zone's Azure Monitor Private Link scope). Azure's
# trusted services keep their way in (bypass AzureServices): the disk encryption sets and KMS (the clusters' keys in
# the platform vault) and the registry's own build tasks. Every workflow that reads a data plane joins the labfw VPN
# first (.github/actions/labfw-vpn).
locals {
  private_endpoints = var.private_endpoints != null
  # Public network access of the environment's services: on without private endpoints
  public_network_access = !local.private_endpoints || try(var.private_endpoints.public_network_access, true)
  private_dns_zone_names = {
    vault    = ["privatelink.vaultcore.azure.net"]
    registry = ["privatelink.azurecr.io"]
    account  = ["privatelink.cognitiveservices.azure.com", "privatelink.openai.azure.com", "privatelink.services.ai.azure.com"]
    blob     = ["privatelink.blob.core.windows.net"]
  }
  private_dns_zone_ids = local.private_endpoints ? {
    for subresource, zones in local.private_dns_zone_names : subresource => [
      for zone in zones : "${var.private_endpoints.dns_zone_resource_group_id}/providers/Microsoft.Network/privateDnsZones/${zone}"
    ]
  } : {}

  # The zones with a private endpoint subnet of their own, snet-<zone>-pe (design section 3.1): what belongs to
  # one zone has its endpoint there, behind the zone's NSG; what belongs to the environment stays in subnet_name.
  zone_private_endpoint_subnets = !local.private_endpoints ? {} : {
    for zone, prefix in var.private_endpoints.zone_address_prefixes : zone => prefix if contains(keys(local.isolation_zones), zone)
  }

  # key => the service, its sub-resource and its zone (null: the shared subnet)
  private_endpoint_targets = !local.private_endpoints ? {} : merge(
    { "kv-platform" = { id = azurerm_key_vault.this.id, name = azurerm_key_vault.this.name, subresource = "vault" } },
    { for zone, vault in azurerm_key_vault.zone : "kv-${zone}" => { id = vault.id, name = vault.name, subresource = "vault", zone = contains(keys(local.zone_private_endpoint_subnets), zone) ? zone : null } },
    local.names.container_registry == null || !local.container_registry_premium ? {} : {
      acr = { id = azurerm_container_registry.this[0].id, name = azurerm_container_registry.this[0].name, subresource = "registry" }
    },
    var.ai_foundry == null ? {} : {
      foundry = { id = azurerm_cognitive_account.agents[0].id, name = azurerm_cognitive_account.agents[0].name, subresource = "account" }
    },
    var.private_endpoints.state_storage_account_id == null ? {} : {
      state = { id = var.private_endpoints.state_storage_account_id, name = element(split("/", var.private_endpoints.state_storage_account_id), 8), subresource = "blob" }
    },
  )
}

# The endpoints and their network interfaces are named after their service, which the conventions
# above named - so by a second pass of the naming policy.
module "endpoint_names" {
  source = "../modules/conventions"

  location    = var.location
  environment = var.environment
  exposure    = var.exposure
  naming      = var.naming
  names = merge(
    { for key, target in local.private_endpoint_targets : "pe/${key}" => { type = "private_endpoint", name = target.name } },
    { for key, target in local.private_endpoint_targets : "nic/${key}" => { type = "network_interface", name = "pe-${target.name}" } },
    { for zone in keys(local.zone_private_endpoint_subnets) : "nsg/${zone}" => { type = "network_security_group", name = "${var.environment}-${zone}-pe" } },
  )
}

resource "azurerm_subnet" "private_endpoints" {
  count = local.private_endpoints ? 1 : 0

  name                              = var.private_endpoints.subnet_name
  resource_group_name               = local.resource_group_name
  virtual_network_name              = azurerm_virtual_network.this[0].name
  address_prefixes                  = [var.private_endpoints.address_prefix]
  private_endpoint_network_policies = "Enabled"

  lifecycle {
    precondition {
      condition     = var.virtual_network_create
      error_message = "private_endpoints puts the endpoints into the environment network that virtual_network_create creates."
    }
  }
}

# A zone's own private endpoint subnet (design section 3.1, R3). From the cells the endpoints are reached only
# through the hub firewall, whose rules let a zone's sources reach only their own zone's vault. Inside this network a
# private endpoint's own route beats every route table, so the firewall never sees those flows: the subnet's NSG lets
# in from this network only the zone's own prefixes (zone_allowed_prefixes: the stateful cluster's nodes of the zone)
# and denies the rest of it; what arrives through the hub - the only other way in - is the firewall's.
# NetworkSecurityGroupEnabled applies the NSG to the endpoints while keeping route tables out of their answers (with
# `Enabled`, answers followed a route table the requests had not: the 2026-10-20 outage of snet-system).
resource "azurerm_subnet" "zone_private_endpoints" {
  for_each = local.zone_private_endpoint_subnets

  name                              = "snet-${each.key}-pe"
  resource_group_name               = local.resource_group_name
  virtual_network_name              = azurerm_virtual_network.this[0].name
  address_prefixes                  = [each.value]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"
}

resource "azurerm_network_security_group" "zone_private_endpoints" {
  for_each = local.zone_private_endpoint_subnets

  name                = module.endpoint_names.names["nsg/${each.key}"]
  location            = var.location
  resource_group_name = local.resource_group_name

  # The zone's own nodes in this network (the stateful cluster's): its vault and its file shares (NFS)
  dynamic "security_rule" {
    for_each = length(lookup(var.private_endpoints.zone_allowed_prefixes, each.key, [])) > 0 ? [1] : []
    content {
      name                       = "zone-sources"
      priority                   = 100
      direction                  = "Inbound"
      access                     = "Allow"
      protocol                   = "Tcp"
      source_address_prefixes    = var.private_endpoints.zone_allowed_prefixes[each.key]
      source_port_range          = "*"
      destination_address_prefix = each.value
      destination_port_ranges    = ["443", "2049"]
    }
  }
  # Nothing else of this network - another zone's nodes would otherwise reach the endpoints directly
  security_rule {
    name                       = "deny-environment-network"
    priority                   = 300
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_address_prefixes    = var.virtual_network_address_space
    source_port_range          = "*"
    destination_address_prefix = "*"
    destination_port_range     = "*"
  }
  # Through the hub (the firewall decides per zone; the management network and the labfw VPN's clients): HTTPS
  security_rule {
    name                       = "https-through-the-hub"
    priority                   = 400
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_address_prefix      = "*"
    source_port_range          = "*"
    destination_address_prefix = each.value
    destination_port_range     = "443"
  }
  security_rule {
    name                       = "deny-all"
    priority                   = 4096
    direction                  = "Inbound"
    access                     = "Deny"
    protocol                   = "*"
    source_address_prefix      = "*"
    source_port_range          = "*"
    destination_address_prefix = "*"
    destination_port_range     = "*"
  }
}

resource "azurerm_subnet_network_security_group_association" "zone_private_endpoints" {
  for_each = local.zone_private_endpoint_subnets

  subnet_id                 = azurerm_subnet.zone_private_endpoints[each.key].id
  network_security_group_id = azurerm_network_security_group.zone_private_endpoints[each.key].id
}

resource "azurerm_private_endpoint" "this" {
  for_each = local.private_endpoint_targets

  name                          = module.endpoint_names.names["pe/${each.key}"]
  location                      = var.location
  resource_group_name           = local.resource_group_name
  subnet_id                     = try(each.value.zone, null) == null ? azurerm_subnet.private_endpoints[0].id : azurerm_subnet.zone_private_endpoints[each.value.zone].id
  custom_network_interface_name = module.endpoint_names.names["nic/${each.key}"]

  private_service_connection {
    name                           = "psc-${each.value.name}"
    private_connection_resource_id = each.value.id
    subresource_names              = [each.value.subresource]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "hub"
    private_dns_zone_ids = local.private_dns_zone_ids[each.value.subresource]
  }
}

# The environment network and the hub, peered both ways, so the hub firewall reaches the endpoints.
resource "azurerm_virtual_network_peering" "environment_to_hub" {
  count = var.hub != null && var.virtual_network_create ? 1 : 0

  name                         = "peer-${var.virtual_network_name}-to-hub"
  resource_group_name          = local.resource_group_name
  virtual_network_name         = azurerm_virtual_network.this[0].name
  remote_virtual_network_id    = local.hub_virtual_network.id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

resource "azurerm_virtual_network_peering" "hub_to_environment" {
  provider = azurerm.hub
  count    = var.hub != null && var.virtual_network_create ? 1 : 0

  name                         = "peer-hub-to-${var.virtual_network_name}"
  resource_group_name          = local.hub_virtual_network.resource_group_name
  virtual_network_name         = local.hub_virtual_network.name
  remote_virtual_network_id    = azurerm_virtual_network.this[0].id
  allow_virtual_network_access = true
  allow_forwarded_traffic      = true
}

# The Terraform state account (Deploy's TF_STATE_STORAGE_ACCOUNT): the workflow creates it before any state exists,
# so it is not a resource of this configuration - only its network access and authentication are set here. Entra
# ID only (the backend's use_azuread_auth), and with public_network_access = false only through its private
# endpoint: Deploy joins the labfw VPN before `terraform init`. Break glass, should the VPN or the endpoint be gone:
# Lab admin `az storage account update --public-network-access Enabled` (Azure Resource Manager stays reachable).
resource "azapi_update_resource" "state_storage" {
  count = local.private_endpoints && try(var.private_endpoints.state_storage_account_id, null) != null ? 1 : 0

  type        = "Microsoft.Storage/storageAccounts@2023-05-01"
  resource_id = var.private_endpoints.state_storage_account_id
  body = {
    properties = {
      allowSharedKeyAccess = false
      publicNetworkAccess  = local.public_network_access ? "Enabled" : "Disabled"
      networkAcls = {
        defaultAction = local.public_network_access ? "Allow" : "Deny"
        bypass        = "AzureServices"
      }
    }
  }

  # The endpoint first, so the runner that applies this still reaches the state afterwards
  depends_on = [azurerm_private_endpoint.this]
}
