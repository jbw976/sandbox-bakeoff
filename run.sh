#!/usr/bin/env bash
# run.sh <container|gvisor|firecracker> <rep>
#
# Sets up one sandbox on this GitHub-hosted runner, runs inner.sh inside it
# (go build, go test, the proxy check, docker and kind), and writes
# out/result-<sandbox>-<rep>.json. T0 is when the job's clock started, after
# the checkouts, so setup time covers only the sandbox's own setup.
set -uo pipefail

sandbox=$1
rep=$2
here=$(cd "$(dirname "$0")" && pwd)
out=$here/out
src=$here/fkro
mkdir -p "$out"

GO_IMAGE=golang:1.27
DIND_IMAGE=docker:dind
CADDY_IMAGE=caddy@sha256:36c24ad91a7ff7bc4c87fe22bfa8df3c4b18da0773d73fc12ee2c52b98c0bb7e

T0=${T0:-$(date +%s.%N)}
setup_ok=false
setup_s=null
notes=""

since_t0() { awk -v a="$T0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }'; }
note() { echo "NOTE: $*"; notes="$notes$*; "; }

# Merge everything we learned into one result file, whatever happened.
finish() {
  local f extra='{}'
  for f in inner docker docker-priv vm; do
    [ -s "$out/$f.json" ] || continue
    if [ "$f" = docker-priv ]; then
      extra=$(jq -c --argjson a "$extra" '$a + with_entries(.key |= "priv_" + .)' "$out/$f.json" 2>/dev/null || echo "$extra")
    else
      extra=$(jq -c --argjson a "$extra" '$a + .' "$out/$f.json" 2>/dev/null || echo "$extra")
    fi
  done
  jq -n \
    --arg sandbox "$sandbox" --argjson rep "$rep" \
    --arg image_os "${ImageOS:-}" --arg image_version "${ImageVersion:-}" \
    --arg os "$(. /etc/os-release && echo "$PRETTY_NAME")" --arg kernel "$(uname -r)" \
    --argjson nproc "$(nproc)" --argjson mem_mb "$(free -m | awk '/^Mem:/ {print $2}')" \
    --arg runner "${RUNNER_NAME:-}" \
    --argjson kvm_present "$kvm_present" --argjson kvm_usable "$kvm_usable" \
    --argjson setup_ok "$setup_ok" --argjson setup_s "$setup_s" \
    --arg notes "$notes" --argjson extra "$extra" \
    --arg run_url "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
    '{sandbox: $sandbox, rep: $rep, image_os: $image_os, image_version: $image_version,
      os: $os, kernel: $kernel, nproc: $nproc, mem_mb: $mem_mb, runner: $runner,
      kvm_present: $kvm_present, kvm_usable: $kvm_usable,
      setup_ok: $setup_ok, setup_s: $setup_s, notes: $notes, run_url: $run_url} + $extra
     | .works = (.setup_ok and .build_rc == 0 and .test_rc == 0 and .proxy_rc == 0)' \
    > "$out/result-$sandbox-$rep.json"
  cat "$out/result-$sandbox-$rep.json"
  # The job passes only if the sandbox runs our workload: build, test, proxy.
  jq -e .works "$out/result-$sandbox-$rep.json" > /dev/null
  exit $?
}

# Every job records KVM, so each push samples it on every runner it gets.
# Making it writable is modelplane's udev rule, with --settle to avoid racing
# the check.
kvm_present=false
kvm_usable=false
[ -e /dev/kvm ] && kvm_present=true
ls -l /dev/kvm 2>&1 || true
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules > /dev/null
sudo udevadm control --reload-rules
sudo udevadm trigger --settle --name-match=kvm 2>/dev/null || true
[ -w /dev/kvm ] && kvm_usable=true
echo "kvm_present=$kvm_present kvm_usable=$kvm_usable image=${ImageOS:-} ${ImageVersion:-}"

# The model proxy: Caddy on the runner forwards only POST /v1/messages to a
# local echo server and answers 403 to everything else, like modelplane's
# proxy minus the API key.
start_proxy() {
  cat > "$here/echo.py" <<'EOF'
from http.server import BaseHTTPRequestHandler, HTTPServer
class Echo(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
HTTPServer(("127.0.0.1", 9000), Echo).serve_forever()
EOF
  nohup python3 "$here/echo.py" > "$out/echo.log" 2>&1 &
  cat > "$here/Caddyfile" <<'EOF'
{
  admin off
}
:8787 {
  @model {
    method POST
    path /v1/messages
  }
  route @model {
    reverse_proxy 127.0.0.1:9000
  }
  respond 403
}
EOF
  docker run -d --name proxy --network host -v "$here/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" || return 1
  for _ in $(seq 30); do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST --data x http://127.0.0.1:8787/v1/messages)" = 200 ]; then
      echo "proxy answers on the runner"
      return 0
    fi
    sleep 1
  done
  docker logs proxy
  return 1
}

kind_bin() {
  if command -v kind > /dev/null; then
    command -v kind
  else
    curl -fsSLo "$here/kind" https://github.com/kubernetes-sigs/kind/releases/latest/download/kind-linux-amd64 && chmod +x "$here/kind" && echo "$here/kind"
  fi
}

# Docker's bridge gateway is the runner as seen from a container.
bridge_gw() { docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}'; }

setup_container() {
  docker pull -q "$GO_IMAGE" && docker pull -q "$DIND_IMAGE" && start_proxy && KIND=$(kind_bin)
}

run_container() {
  local gw
  gw=$(bridge_gw)
  timeout 30m docker run --rm -v "$src:/src" -v "$here:/bakeoff:ro" -v "$out:/out" -w /src \
    "$GO_IMAGE" sh /bakeoff/inner.sh /src /out/inner.json "http://$gw:8787" build test proxy
  # Docker inside the sandbox as the agent would get it: no privileges, no
  # host socket. Then with --privileged, to show what kind needs.
  timeout 10m docker run --rm -v "$here:/bakeoff:ro" -v "$out:/out" -v "$KIND:/usr/local/bin/kind:ro" \
    --entrypoint sh "$DIND_IMAGE" /bakeoff/dind.sh plain /out/docker.json
  timeout 15m docker run --rm --privileged -v /lib/modules:/lib/modules:ro -v "$here:/bakeoff:ro" -v "$out:/out" \
    -v "$KIND:/usr/local/bin/kind:ro" --entrypoint sh "$DIND_IMAGE" /bakeoff/dind.sh plain /out/docker-priv.json
}

setup_gvisor() {
  local url=https://storage.googleapis.com/gvisor/releases/release/latest/x86_64
  # gVisor ships runsc as a tarball with the gvisor-bin/ sidecars it needs
  # next to it (https://gvisor.dev/docs/user_guide/install/).
  (cd "$here" && curl -fsSLO "$url/gvisor.tar.zstd" && curl -fsSLO "$url/gvisor.tar.zstd.sha512" \
    && sha512sum -c gvisor.tar.zstd.sha512) || return 1
  sudo tar --zstd -xf "$here/gvisor.tar.zstd" -C /usr/local/bin || return 1
  runsc --version || return 1
  # runsc for the build, and runsc-dind with the flags gVisor's
  # Docker-in-gVisor guide adds. No --platform, so both use the default
  # (systrap).
  local f=/etc/docker/daemon.json cur='{}'
  [ -s "$f" ] && cur=$(sudo cat "$f")
  echo "$cur" | jq '.runtimes.runsc = {path: "/usr/local/bin/runsc"}
    | .runtimes["runsc-dind"] = {path: "/usr/local/bin/runsc", runtimeArgs: ["--net-raw", "--allow-packet-socket-write"]}' \
    | sudo tee "$f"
  sudo systemctl restart docker || return 1
  docker pull -q "$GO_IMAGE" && docker pull -q "$DIND_IMAGE" || return 1
  # Prove the container really runs on gVisor: its kernel log is gVisor's
  # and its kernel version isn't the host's. dmesg needs CAP_SYSLOG, which
  # Docker drops by default.
  docker run --rm --runtime=runsc --cap-add SYSLOG "$GO_IMAGE" sh -c 'uname -r; dmesg' | tee "$out/gvisor-dmesg.txt"
  local k
  k=$(head -n1 "$out/gvisor-dmesg.txt")
  grep -qi gvisor "$out/gvisor-dmesg.txt" || { [ -n "$k" ] && [ "$k" != "$(uname -r)" ]; } || return 1
  # Docker's restart above would have killed the proxy, so start it after.
  start_proxy && KIND=$(kind_bin)
}

run_gvisor() {
  local gw
  gw=$(bridge_gw)
  timeout 40m docker run --rm --runtime=runsc -v "$src:/src" -v "$here:/bakeoff:ro" -v "$out:/out" -w /src \
    "$GO_IMAGE" sh /bakeoff/inner.sh /src /out/inner.json "http://$gw:8787" build test proxy
  # --cap-add all grants nothing on the host under gVisor; it's what the
  # Docker-in-gVisor guide runs.
  timeout 15m docker run --rm --runtime=runsc-dind --cap-add all --security-opt seccomp=unconfined \
    -v "$here:/bakeoff:ro" -v "$out:/out" -v "$KIND:/usr/local/bin/kind:ro" \
    --entrypoint sh "$DIND_IMAGE" /bakeoff/dind.sh gvisor /out/docker.json
}

setup_firecracker() {
  if [ "$kvm_usable" != true ]; then
    note "no usable /dev/kvm on this runner"
    return 1
  fi
  # The VM's network, from modelplane: a tap device and NAT to the internet.
  # Docker sets FORWARD to drop, hence the explicit accepts.
  sudo ip tuntap add vm0 mode tap user "$USER"
  sudo ip addr add 192.168.100.1/30 dev vm0
  sudo ip link set vm0 up
  sudo sysctl -qw net.ipv4.ip_forward=1
  local uplink
  uplink=$(ip route show default | awk '{print $5; exit}')
  sudo iptables -t nat -A POSTROUTING -s 192.168.100.0/30 -o "$uplink" -j MASQUERADE
  sudo iptables -I FORWARD 1 -i vm0 -o "$uplink" -j ACCEPT
  sudo iptables -I FORWARD 1 -o vm0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  start_proxy || return 1
  nix build "$here/vm#nixosConfigurations.bakeoff.config.microvm.declaredRunner" -o "$here/vmrun" || return 1
  sudo mkdir -p /mnt/vm
  sudo chown "$USER" /mnt/vm
  touch "$here/bakeoff-in"
  tar -cf /mnt/vm/in.tar -C "$here" bakeoff-in inner.sh fkro || return 1
  truncate -s 1G /mnt/vm/out.tar
}

run_firecracker() {
  local s rc
  s=$(date +%s.%N)
  (cd /mnt/vm && timeout 40m "$here/vmrun/bin/microvm-run" < /dev/null 2>&1 | tee "$out/vm-console.log")
  rc=$?
  jq -n --argjson rc "$rc" --argjson s "$(awk -v a="$s" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }')" \
    '{vm_rc: $rc, vm_wall_s: $s}' > "$out/vm.json"
  mkdir -p "$out/vm-out"
  tar -xf /mnt/vm/out.tar -C "$out/vm-out" && cp "$out/vm-out/inner.json" "$out/inner.json"
}

trap finish EXIT

echo "::group::setup $sandbox"
if "setup_$sandbox"; then
  setup_ok=true
fi
setup_s=$(since_t0)
echo "::endgroup::"
echo "setup_ok=$setup_ok setup_s=$setup_s"
$setup_ok || exit 1

"run_$sandbox"

# A VM's boot is part of what it costs to set up.
if [ "$sandbox" = firecracker ] && [ -s "$out/inner.json" ]; then
  setup_s=$(awk -v a="$setup_s" -v b="$(jq .boot_s "$out/inner.json")" 'BEGIN { printf "%.1f", a + b }')
fi
