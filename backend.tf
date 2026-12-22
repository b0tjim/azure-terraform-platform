# Partial configuration: the storage account details are supplied at init time
# (see scripts/bootstrap-state.sh and the README), so no names are hard-coded.
terraform {
  backend "azurerm" {
    use_oidc         = true # log in with the same OIDC identity as the provider
    use_azuread_auth = true # read/write the blob as that identity; the default is to look up the account key
  }
}
