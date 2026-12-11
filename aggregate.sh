#!/usr/bin/env bash
# aggregate.sh <dir>: turn every result-*.json under <dir> into markdown tables.
set -euo pipefail

find "$1" -name 'result-*.json' -exec cat {} + | jq -rs '
  def median: map(select(. != null)) | sort
    | if length == 0 then "-" elif length % 2 == 1 then .[length / 2 | floor]
      else ((.[length / 2 - 1] + .[length / 2]) / 2 * 10 | round / 10) end;
  def count(f): "\(map(select(f)) | length)/\(length)";
  def yn(rc): if rc == null then "-" elif rc == 0 then "y" else "n" end;

  "## Per sandbox\n",
  "| sandbox | works | go build | go test | proxy | docker inside | kind inside | docker (privileged dind) | kind (privileged dind) | setup s (median) | build s | test s | kind s | KVM present | KVM usable |",
  "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
  (group_by(.sandbox)[] |
    "| \(.[0].sandbox) | \(count(.works)) | \(count(.build_rc == 0)) | \(count(.test_rc == 0)) | \(count(.proxy_rc == 0)) | \(count(.docker_rc == 0)) | \(count(.kind_rc == 0)) | \(if .[0].sandbox == "container" then count(.priv_docker_rc == 0) else "-" end) | \(if .[0].sandbox == "container" then count(.priv_kind_rc == 0) else "-" end) | \(map(.setup_s) | median) | \(map(.build_s) | median) | \(map(.test_s) | median) | \(map(if .kind_rc == 0 then .kind_s else null end) | median) | \(count(.kvm_present)) | \(count(.kvm_usable)) |"),
  "",
  "## Per job\n",
  "| sandbox | rep | image | kernel | KVM | setup s | build | test | proxy | docker | kind | build s | test s | notes |",
  "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|",
  (sort_by(.sandbox, .rep)[] |
    "| \(.sandbox) | \(.rep) | \(.image_os) \(.image_version) | \(.kernel) | \(.kvm_present)/\(.kvm_usable) | \(.setup_s) | \(yn(.build_rc)) | \(yn(.test_rc)) | \(yn(.proxy_rc)) | \(yn(.docker_rc)) | \(yn(.kind_rc)) | \(.build_s // "-") | \(.test_s // "-") | \(.notes) |")
'
