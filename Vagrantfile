# -*- mode: ruby -*-
# vi: set ft=ruby :

# Three VMs on a host-only private network, mirroring the shape of a small
# production estate: a control node that owns configuration management and
# cluster access, a container host running the Kubernetes cluster, and a
# database server that deliberately lives outside the cluster.
#
# The database being off-cluster is the point. Managed PostgreSQL is what most
# teams actually run, so the chart is built to talk to an endpoint it does not
# own — and `postgresql.mode=in-cluster` exists as the alternative rather than
# the default.
#
#   vagrant up                 bring up all three and provision them
#   vagrant ssh control        Ansible control node
#   vagrant provision control  re-run the playbook (idempotent)
#
# Routing note: kind runs its nodes as containers on a Docker bridge inside the
# `kind` VM. Pod egress is SNATed to that VM's address on 192.168.56.0/24, so
# pods reach 192.168.56.12:5432 with no extra routes. That is why pg_hba scopes
# access to the subnet rather than to a pod CIDR.

NETWORK_PREFIX = "192.168.56"

NODES = [
  {
    name:     "control",
    ip:       "#{NETWORK_PREFIX}.10",
    cpus:     1,
    memory:   1536,
    playbook: true
  },
  {
    name:   "kind",
    ip:     "#{NETWORK_PREFIX}.11",
    cpus:   4,
    # 8 GB rather than 6: Cilium replaced kindnet, which costs roughly 250 MB
    # per agent across three nodes plus the operator and the Envoy proxy that
    # serves Gateway API. ArgoCD is the other large tenant.
    memory: 8192
  },
  {
    name:   "db",
    ip:     "#{NETWORK_PREFIX}.12",
    cpus:   2,
    memory: 2048
  },
  {
    # HashiCorp Vault, deliberately outside the cluster.
    #
    # A Vault running as pods in the cluster it protects is circular: recovering
    # the cluster needs the secrets, and reaching the secrets needs the cluster.
    # Keeping it on its own host also means the unseal keys are never adjacent to
    # the workloads that consume the secrets.
    name:   "vault",
    ip:     "#{NETWORK_PREFIX}.13",
    cpus:   1,
    memory: 1024
  }
]

BOX = "bento/ubuntu-22.04"

Vagrant.configure("2") do |config|
  config.vm.box = BOX
  config.vm.box_check_update = false

  # The default rsync/vboxsf sync is not needed on every node and slows boot.
  config.vm.synced_folder ".", "/vagrant", disabled: true

  NODES.each do |node|
    config.vm.define node[:name] do |machine|
      machine.vm.hostname = node[:name]
      machine.vm.network "private_network", ip: node[:ip]

      machine.vm.provider "virtualbox" do |vb|
        vb.name   = "todo-lab-#{node[:name]}"
        vb.cpus   = node[:cpus]
        vb.memory = node[:memory]
        # Host DNS resolution inside the guest; without it apt is slow to start.
        vb.customize ["modifyvm", :id, "--natdnshostresolver1", "on"]
        vb.customize ["modifyvm", :id, "--ioapic", "on"]
      end

      # Every node gets the same /etc/hosts entries and a shared key so the
      # control node can reach the others without interactive host verification.
      machine.vm.provision "shell",
        name: "bootstrap",
        path: "scripts/provision/bootstrap-node.sh",
        args: [node[:name], NETWORK_PREFIX]

      if node[:playbook]
        # Only the control node gets the repository and Ansible. It then
        # configures the other two over SSH, exactly as a real control node
        # would — nothing is provisioned locally on db or kind.
        # dmode/fmode are not cosmetic. VirtualBox mounts a synced folder 777 by
        # default, and that breaks this node in two separate ways:
        #
        #   1. Ansible refuses to read an ansible.cfg out of a world-writable
        #      directory. It warns and carries on with defaults, which drops
        #      `inventory = inventory/hosts.ini` — so every play matches zero
        #      hosts, `ansible-playbook` still exits 0, and the run looks like a
        #      success while having provisioned nothing.
        #   2. The per-machine SSH keys under .vagrant/ would be world-readable,
        #      and OpenSSH rejects a private key that permissive outright.
        #
        # 0600 files satisfy both; 0750 directories keep the config readable to
        # Ansible without being world-writable. vboxsf applies these uniformly
        # and ignores in-guest chmod, so they have to be set at mount time.
        machine.vm.synced_folder ".", "/opt/infra", type: "virtualbox",
          mount_options: ["dmode=750", "fmode=600"]

        machine.vm.provision "shell",
          name: "install-ansible",
          path: "scripts/provision/install-ansible.sh"

        machine.vm.provision "shell",
          name: "run-playbook",
          privileged: false,
          inline: <<-SHELL
            set -eu
            cd /opt/infra/ansible
            echo "==> waiting for db, kind and vault to accept SSH"
            for host in #{NETWORK_PREFIX}.11 #{NETWORK_PREFIX}.12 #{NETWORK_PREFIX}.13; do
              for _ in $(seq 1 30); do
                nc -z "$host" 22 && break
                sleep 2
              done
            done
            echo "==> running site.yml"
            ansible-playbook site.yml
          SHELL
      end
    end
  end
end
