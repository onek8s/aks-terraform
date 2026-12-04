# The keys of the stateful cluster's persistent volumes - OneK8s design section 4.2: one per isolation
# zone (portable_disk_zones), so disabling `key-sf-pv-<zone>` makes that zone's data unreadable and
# leaves the other zones alone. The platform's `portable-disk-<zone>` StorageClass (aks-fluxcd-platform
# infrastructure/storage) names the zone's disk encryption set; the cluster's Azure Disk CSI driver
# reads the set through the root's `Portable disks` role.
#
# The environment's, not a cluster's: a portable disk outlives the cluster it was created in, so its
# key and set must too - a key deleted with a cluster would leave its disks unreadable.
resource "azurerm_key_vault_key" "portable_disks" {
  for_each = toset(var.portable_disk_zones)

  name         = "key-sf-pv-${each.key}"
  key_vault_id = azurerm_key_vault.this.id
  key_type     = "RSA"
  key_size     = 2048
  key_opts     = ["encrypt", "decrypt", "wrapKey", "unwrapKey"]

  # Never expires; a new version every year, which the disk encryption set follows by itself.
  rotation_policy {
    automatic {
      time_after_creation = "P1Y"
    }
  }
}

resource "azurerm_disk_encryption_set" "portable_disks" {
  for_each = toset(var.portable_disk_zones)

  name                      = local.names["portable_disk_encryption_set/${each.key}"]
  location                  = var.location
  resource_group_name       = local.resource_group_name
  key_vault_key_id          = azurerm_key_vault_key.portable_disks[each.key].versionless_id
  auto_key_rotation_enabled = true
  encryption_type           = "EncryptionAtRestWithCustomerKey"

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "portable_disks_key" {
  for_each = toset(var.portable_disk_zones)

  principal_id         = azurerm_disk_encryption_set.portable_disks[each.key].identity[0].principal_id
  scope                = azurerm_key_vault_key.portable_disks[each.key].resource_versionless_id
  role_definition_name = "Key Vault Crypto Service Encryption User"
  principal_type       = "ServicePrincipal"
}
