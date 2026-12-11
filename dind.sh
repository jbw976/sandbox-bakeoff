#!/bin/sh
# dind.sh <plain|gvisor> <outfile>
#
# Runs in a docker:dind container under the sandbox's runtime. Starts dockerd,
# then runs inner.sh's docker and kind phases against it.

mode=$1
outfile=$2
unset DOCKER_HOST

# dind is docker:dind's wrapper that sets up nested cgroup v2. Without it,
# kind's node container never reaches multi-user.target.
case $mode in
  gvisor)
    # From gVisor's Docker-in-gVisor guide and its start-dockerd.sh
    # (https://github.com/google/gvisor/blob/master/images/basic/docker/start-dockerd.sh):
    # gVisor only supports tmpfs as an overlay upper layer, and dockerd's own
    # iptables setup doesn't work inside the sandbox, so we NAT by hand.
    apk add --no-cache iproute2 iptables >/dev/null
    mkdir -p /var/lib/docker
    mount -t tmpfs -o size=6G tmpfs /var/lib/docker
    dev=$(ip route show default | sed 's/.*\sdev\s\(\S*\)\s.*$/\1/')
    addr=$(ip addr show dev "$dev" | grep -w inet | sed 's/^\s*inet\s\(\S*\)\/.*$/\1/')
    mtu=$(ip -o link show dev "$dev" | sed -n 's/.*mtu \([0-9]*\).*/\1/p')
    ipt=iptables
    if command -v iptables-legacy >/dev/null 2>&1; then ipt=iptables-legacy; fi
    echo 1 > /proc/sys/net/ipv4/ip_forward
    $ipt -t nat -A POSTROUTING -o "$dev" -j SNAT --to-source "$addr" -p tcp
    $ipt -t nat -A POSTROUTING -o "$dev" -j SNAT --to-source "$addr" -p udp
    dind dockerd --iptables=false --ip6tables=false ${mtu:+--mtu="$mtu"} > /tmp/dockerd.log 2>&1 &
    ;;
  *)
    dind dockerd > /tmp/dockerd.log 2>&1 &
    ;;
esac

i=0
until docker info > /dev/null 2>&1; do
  i=$((i + 1))
  if [ $i -gt 60 ]; then
    echo "dockerd did not come up in 60s"
    break
  fi
  sleep 1
done
echo "::group::dockerd log"
tail -n 40 /tmp/dockerd.log
echo "::endgroup::"

sh /bakeoff/inner.sh / "$outfile" none docker kind
