/*
 * registry-harbor-node -- NexusPlatform Harbor registry application node template
 * (Phase 0.L.4).
 *
 * Per-engine template. Installs Docker CE + the docker compose plugin + the
 * Harbor offline installer (component images baked in) + cosign. Two instances
 * clone into the 09-platform tier per vms.yaml:
 *   - registry-1 (.115) + registry-2 (.116)  HA app pair (round-robin DNS
 *     registry.nexus.lab; both are equal stateless front doors -- state is
 *     external: blobs in MinIO S3, DB+cache on the registry-pg HA pair). ADR-0036.
 *
 *   - OS: Debian 13. Default RAM 4 GB (the Harbor compose stack is heavier).
 *   - Single disk 80 GB (blobs in MinIO -> the app node only holds Harbor's own
 *     component images + logs + trivy DB cache).
 *   - Dual-NIC: ethernet0 = VMnet11 (Harbor HTTPS :443), ethernet1 = VMnet10
 *     (backplane: to the registry-pg datastore VIP).
 *
 * docker.service is delivered DISABLED (firstboot does NOT start it; the Terraform
 * harbor-config overlay connects the backplane, renders harbor.yml -- TLS from
 * Vault PKI, external DB/Redis -> the VIP, S3 storage -> MinIO, OIDC -> Vault --
 * then starts docker + runs `./install.sh --with-trivy`). firstboot writes the
 * node identity (NEXUS_ROLE=registry-harbor).
 *
 * Build:   cd packer/registry-harbor-node; packer init .; packer build .
 */

packer {
  required_version = ">= 1.11.0"
  required_plugins {
    vmware  = { version = ">= 1.0.11", source = "github.com/hashicorp/vmware" }
    ansible = { version = ">= 1.1.1", source = "github.com/hashicorp/ansible" }
  }
}

source "vmware-iso" "registry-harbor-node" {
  vm_name          = var.vm_name
  output_directory = var.output_directory

  iso_url      = var.iso_url
  iso_checksum = var.iso_checksum

  guest_os_type = "debian12-64"
  cpus          = var.cpus
  memory        = var.memory_mb
  disk_size     = var.disk_gb * 1024
  disk_type_id  = 0

  network_adapter_type = "vmxnet3"
  network              = "nat"

  version = "20"

  http_directory = "http"
  boot_wait      = var.boot_wait
  boot_command = [
    "<esc><wait>",
    "auto ",
    "url=http://{{ .HTTPIP }}:{{ .HTTPPort }}/preseed.cfg ",
    "language=en country=US locale=en_US.UTF-8 keymap=us ",
    "hostname=${var.vm_name} domain=nexus.local ",
    "priority=critical ",
    "interface=auto ",
    "<enter>"
  ]

  communicator           = "ssh"
  ssh_username           = var.ssh_username
  ssh_password           = var.ssh_password
  ssh_timeout            = var.ssh_timeout
  ssh_handshake_attempts = 200

  shutdown_command = "echo '${var.ssh_password}' | sudo -S -E shutdown -P now"
  shutdown_timeout = "5m"

  headless        = true
  skip_compaction = false

  vmx_remove_ethernet_interfaces = true

  vmx_data = {
    "annotation"           = "registry-harbor-node template (Phase 0.L.4) -- built by Packer; Docker CE + Harbor ${var.harbor_version} offline installer + cosign; HA registry app node"
    "tools.upgrade.policy" = "useGlobal"
  }
}

build {
  name    = "registry-harbor-node"
  sources = ["source.vmware-iso.registry-harbor-node"]

  provisioner "file" {
    source      = "files/nftables.conf"
    destination = "/tmp/nftables.conf"
  }
  provisioner "file" {
    source      = "files/chrony.conf"
    destination = "/tmp/chrony.conf"
  }

  provisioner "shell" {
    inline = [
      "echo 'Waiting for systemd to settle...'",
      "sudo systemctl is-system-running --wait || true",
      "echo 'Installing Ansible + prerequisites...'",
      "sudo apt-get update -qq",
      "sudo apt-get install -y -qq python3 python3-apt sudo ansible curl ca-certificates gnupg openssl jq unzip apt-transport-https lsb-release"
    ]
  }

  provisioner "ansible-local" {
    playbook_file = "ansible/playbook.yml"
    role_paths = [
      "../_shared/ansible/roles/nexus_identity",
      "../_shared/ansible/roles/nexus_network",
      "../_shared/ansible/roles/nexus_firewall",
      "../_shared/ansible/roles/nexus_observability",
      "../_shared/ansible/roles/registry_firstboot",
      "ansible/roles/registry_harbor",
    ]
    extra_arguments = [
      "--extra-vars", "target_user=${var.ssh_username}",
      "--extra-vars", "registry_harbor_version=${var.harbor_version}",
      "--extra-vars", "registry_cosign_version=${var.cosign_version}",
      "--extra-vars", "registry_docker_channel=${var.docker_channel}",
    ]
  }

  provisioner "shell" {
    inline = [
      "echo '--- registry-harbor-node post-install checks ---'",
      "test -x /usr/bin/docker",
      "/usr/bin/docker --version",
      "docker compose version >/dev/null 2>&1 || sudo docker compose version",
      "test -x /usr/local/bin/cosign",
      "/usr/local/bin/cosign version || true",
      "test -s /opt/harbor/install.sh",
      "test -s /opt/harbor/harbor.yml.tmpl",
      "ls /opt/harbor/*.tar.gz >/dev/null 2>&1 || (echo 'ERROR: Harbor offline image bundle (*.tar.gz) missing in /opt/harbor' && exit 1)",
      "systemctl cat registry-node-firstboot.service > /dev/null",
      "systemctl is-enabled registry-node-firstboot",
      "systemctl is-enabled ssh",
      "systemctl is-enabled nftables",
      "systemctl is-enabled chrony",
      "systemctl is-enabled prometheus-node-exporter",
      "systemctl is-enabled docker.service 2>&1 | grep -qE '^(disabled|masked)$' || (echo 'ERROR: docker.service not disabled at bake' && exit 1)",
      "getent group registry",
      "echo '--- cleanup ---'",
      "sudo apt-get clean",
      "sudo rm -rf /var/lib/apt/lists/*",
      "sudo truncate -s 0 /etc/machine-id",
      "sudo rm -f /var/lib/dbus/machine-id && sudo ln -s /etc/machine-id /var/lib/dbus/machine-id",
      "sudo rm -f /var/lib/systemd/random-seed",
      "sudo rm -f /etc/ssh/ssh_host_*",
      "history -c || true",
      "sudo rm -f /home/${var.ssh_username}/.bash_history || true"
    ]
  }

  post-processor "manifest" {
    output     = "${var.output_directory}/packer-manifest.json"
    strip_path = true
  }
}
