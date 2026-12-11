#!/bin/sh
# inner.sh <srcdir> <outfile> <proxy-url> <phase>...
#
# Runs inside a sandbox (a golang container, a docker:dind container, or the
# Firecracker VM), so it sticks to POSIX sh and busybox-level tools. Each phase
# is timed with /proc/uptime, which every one of those provides, and the
# results go to <outfile> as a flat JSON object.

src=$1
outfile=$2
proxy=$3
shift 3

# CGO off and VCS stamping off keep the build the same in every sandbox: the
# VM has no C compiler, and a checkout owned by another uid makes git refuse
# to report VCS status.
export CGO_ENABLED=0 GOTOOLCHAIN=auto GOFLAGS=-buildvcs=false

up() { cut -d' ' -f1 /proc/uptime; }

# In the VM, uptime when this script starts is how long the guest took to boot.
json="\"boot_s\": $(up)"

phase() {
  name=$1
  shift
  echo "::group::phase $name"
  s=$(up)
  "$@"
  rc=$?
  e=$(up)
  echo "::endgroup::"
  secs=$(awk -v s="$s" -v e="$e" 'BEGIN { printf "%.1f", e - s }')
  echo "phase $name: rc=$rc ${secs}s"
  json="$json, \"${name}_rc\": $rc, \"${name}_s\": $secs"
}

do_build() { cd "$src" && go version && go build ./...; }

do_test() { cd "$src" && go test ./...; }

# The proxy forwards only POST /v1/messages to an echo server on the runner,
# so a good answer is our own body back, and anything else is a 403.
do_proxy() {
  body='{"model":"bakeoff","messages":[{"role":"user","content":"ping"}]}'
  got=$(curl -sS -m 15 -X POST -H 'content-type: application/json' --data "$body" "$proxy/v1/messages") || return 1
  echo "POST $proxy/v1/messages -> $got"
  [ "$got" = "$body" ] || return 1
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 "$proxy/v1/models")
  echo "GET $proxy/v1/models -> $code"
  [ "$code" = 403 ]
}

do_docker() { docker run --rm hello-world; }

do_kind() {
  kind create cluster --name bakeoff --wait 3m || return 1
  kind delete cluster --name bakeoff
}

for p in "$@"; do
  case $p in
    build) phase build do_build ;;
    test) phase test do_test ;;
    proxy) phase proxy do_proxy ;;
    docker) phase docker do_docker ;;
    kind) phase kind do_kind ;;
    *) echo "unknown phase $p" ;;
  esac
done

echo "{ $json }" > "$outfile"
cat "$outfile"
