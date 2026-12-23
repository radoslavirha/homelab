# ── Server2 cluster — bootstrap ──────────────────────────────────────────────
# Provisions the Talos Linux cluster and writes credentials to ../credentials/.
# Run first before platform or apps.
#
# Usage:
#   cd iac/clusters/server2/bootstrap
#   terraform init && terraform apply

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    talos = { source = "siderolabs/talos" }
  }

  # State is a local file. A remote backend is still wanted, nothing is built for it (docs/iac.md).
  # backend "s3" {
  #   bucket                      = "terraform-state"
  #   key                         = "clusters/server2/bootstrap/terraform.tfstate"
  #   endpoint                    = "https://minio.server3.homelab.irha.cz"
  #   region                      = "us-east-1"
  #   skip_credentials_validation = true
  #   skip_metadata_api_check     = true
  #   skip_region_validation      = true
  #   force_path_style            = true
  # }

}

provider "talos" {}

module "bootstrap" {
  source = "../../../modules/bootstrap"

  # ── Cluster identity ──────────────────────────────────────────────────────
  cluster_name = "server2"

  # ── Node network ─────────────────────────────────────────────────────────
  controlplane_ips = ["192.168.1.201"]
  worker_ips       = []
  # cluster_vip    = ""    # set when adding a second controlplane for HA

  # ── Talos ──────────────────────────────────────────────────────────────────
  # Frozen at the bootstrap value. NOT bumped by Renovate, NOT bumped on upgrade.
  talos_secrets_contract = "v1.12.6"

  # renovate: datasource=github-releases depName=siderolabs/talos
  talos_version = "v1.13.10"
  # renovate: datasource=github-releases depName=kubernetes/kubernetes extractVersion=^v(?<version>.*)$
  kubernetes_version = "1.36.4"

  # Schematic includes: siderolabs/iscsi-tools + siderolabs/util-linux-tools
  # Regenerate at https://factory.talos.dev when extensions change.
  talos_schematic_id = "613e1592b2da41ae5e265e8789429f22e121aab91cb4deb6bc3c0b6262961245"

  # ── OS install disk ────────────────────────────────────────────────────────
  # Discovery: talosctl get disks -n 192.168.1.201 --insecure
  # SK hynix BC501 HFM256GDJTNG-8310A (ND88N747210509206)
  install_disk_selector = { wwid = "eui.ace42e8170382260" }

  # ── Longhorn data disks ────────────────────────────────────────────────────
  # KINGSTON SHFS37A — dedicated SATA SSD mounted at /var/lib/longhorn
  longhorn_disks = {
    "192.168.1.201" = { device = "/dev/disk/by-id/wwn-0x50026b725b05e218" }
  }

  # ── kube-apiserver OIDC ────────────────────────────────────────────────────
  # Trust THIS cluster's Headlamp provider in Authentik, so a Headlamp login is a
  # Kubernetes identity and RBAC applies to it. server2 is the canary for this:
  # platform-only and the least used, so its kube-apiserver restarting costs least.
  #
  # The issuer's TRAILING SLASH is load-bearing. kube-apiserver compares
  # --oidc-issuer-url to the token's `iss` exactly, and Authentik's per_provider
  # issuer ends in `/`.
  #
  # Claims take the module defaults: username from `sub` (the Authentik username,
  # sub_mode user_username) prefixed `oidc:`, groups from `roles`. RBAC for those
  # groups: gitops/k8s-manifests/server2/headlamp/ClusterRoleBinding.headlamp-oidc.yaml.
  apiserver_oidc = {
    issuer_url = "https://auth.irha.cz/application/o/headlamp-server2-production/"
    client_id  = "headlamp-server2-production"
  }

  # ── Credentials output ─────────────────────────────────────────────────────
  credentials_dir = "${path.root}/../credentials"
}
