# The Firecracker microVM for the bakeoff, cut down from modelplane's review VM
# (https://github.com/modelplaneai/modelplane/blob/79590622c7e6ee7e01b4ef959bc3a5621930dfb2/hack/review-vm/flake.nix).
#
# The job arrives as a tar on a read-only disk: inner.sh and the function-kro
# checkout. The VM runs inner.sh and writes its results as a tar to a second
# disk. Its network is a tap device; the runner is 192.168.100.1.
{
  description = "Firecracker microVM for the sandbox bakeoff";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { nixpkgs, microvm, ... }:
    {
      nixosConfigurations.bakeoff = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          microvm.nixosModules.microvm
          (
            { pkgs, lib, ... }:
            {
              system.stateVersion = "26.05";

              microvm = {
                hypervisor = "firecracker";
                vcpu = 4;
                mem = 10240;

                interfaces = [
                  {
                    type = "tap";
                    id = "vm0";
                    mac = "02:00:00:00:00:01";
                  }
                ];

                # The runner creates these in the directory it starts the VM
                # from. The job finds its in and out disks by content and size
                # rather than by device name.
                volumes = [
                  {
                    image = "docker.img";
                    mountPoint = "/var/lib/docker";
                    size = 20480;
                  }
                  {
                    image = "work.img";
                    mountPoint = "/work";
                    size = 20480;
                  }
                  {
                    image = "in.tar";
                    mountPoint = null;
                    autoCreate = false;
                    readOnly = true;
                  }
                  {
                    image = "out.tar";
                    mountPoint = null;
                    autoCreate = false;
                  }
                ];
              };

              networking = {
                hostName = "bakeoff";
                useNetworkd = true;
                useDHCP = false;
                enableIPv6 = false;
                firewall.enable = false;
              };
              systemd.network.networks."10-vm0" = {
                matchConfig.MACAddress = "02:00:00:00:00:01";
                address = [ "192.168.100.2/30" ];
                routes = [ { Gateway = "192.168.100.1"; } ];
                dns = [
                  "1.1.1.1"
                  "8.8.8.8"
                ];
              };

              virtualisation.docker.enable = true;

              # Firecracker has no power-off device, so a halted guest leaves
              # it running. It exits on a guest reboot.
              systemd.services.bakeoff = {
                wantedBy = [ "multi-user.target" ];
                after = [
                  "network-online.target"
                  "docker.service"
                ];
                wants = [ "network-online.target" ];
                requires = [ "docker.service" ];
                path = with pkgs; [
                  bash
                  coreutils
                  curl
                  docker
                  findutils
                  gawk
                  git
                  gnugrep
                  gnused
                  gnutar
                  go
                  kind
                  util-linux
                ];
                environment = {
                  HOME = "/root";
                  TMPDIR = "/work/tmp";
                  GOPATH = "/work/go";
                  GOCACHE = "/work/gocache";
                };
                serviceConfig = {
                  Type = "oneshot";
                  StandardOutput = "journal+console";
                  StandardError = "journal+console";
                };
                script = ''
                  set +e
                  mkdir -p /work/tmp /work/out /work/job
                  for d in /dev/vd?; do
                    if tar -tf "$d" 2>/dev/null | grep -qx bakeoff-in; then in=$d; fi
                    if [ "$(blockdev --getsize64 "$d")" = 1073741824 ]; then out=$d; fi
                  done
                  echo "in=$in out=$out"
                  tar -xf "$in" -C /work/job
                  sh /work/job/inner.sh /work/job/fkro /work/out/inner.json http://192.168.100.1:8787 build test proxy docker kind
                  tar -cf "$out" -C /work/out .
                  sync
                  ${lib.getExe' pkgs.systemd "systemctl"} reboot
                '';
              };
            }
          )
        ];
      };
    };
}
