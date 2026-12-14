#!/usr/bin/env bash
# Installs the pinned Terraform and Terragrunt versions and verifies them.
#
# Required: TERRAFORM_VERSION, TERRAGRUNT_VERSION
# Optional: TOOLS_MIRROR_S3   S3 prefix holding terragrunt/v<version>/{terragrunt_linux_amd64,SHA256SUMS}
#
# Terragrunt sources, tried in order: S3 mirror, GitHub REST asset endpoint, github.com
# release URL. The binary must be an ELF file and, when SHA256SUMS is available, match it.

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
require TERRAFORM_VERSION TERRAGRUNT_VERSION

echo "Installing Terraform ${TERRAFORM_VERSION} and Terragrunt ${TERRAGRUNT_VERSION}"
command -v unzip >/dev/null 2>&1 || yum install -y unzip
command -v jq >/dev/null 2>&1 || yum install -y jq

CURL_OPTS=(--fail --location --proto '=https' --tlsv1.2 --silent --show-error
           --retry 4 --retry-delay 5 --retry-connrefused
           --connect-timeout 15 --max-time 900)
if curl --help all 2>/dev/null | grep -q -- '--retry-all-errors'; then
  CURL_OPTS+=(--retry-all-errors)
fi
fetch() { curl "${CURL_OPTS[@]}" -o "$2" "$1"; }

# ---- Terraform ---------------------------------------------------------------------------
fetch "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_amd64.zip" /tmp/terraform.zip
unzip -o /tmp/terraform.zip terraform -d /usr/local/bin
chmod +x /usr/local/bin/terraform

# ---- Terragrunt --------------------------------------------------------------------------
DL=/tmp/tg-download
rm -rf "$DL" && mkdir -p "$DL"
GH_REPO="https://api.github.com/repos/gruntwork-io/terragrunt"

fetch_asset() {
  curl "${CURL_OPTS[@]}" -H 'Accept: application/octet-stream' -o "$2" "${GH_REPO}/releases/assets/$1"
}
asset_id() {
  local id=""
  if command -v jq >/dev/null 2>&1; then
    id=$(jq -r --arg n "$2" '.assets[] | select(.name == $n) | .id' "$1" 2>/dev/null) || id=""
  fi
  if [ -z "$id" ] || [ "$id" = "null" ]; then
    id=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(next((a["id"] for a in d["assets"] if a["name"] == sys.argv[2]), ""))' "$1" "$2" 2>/dev/null) || id=""
  fi
  printf '%s' "$id"
}
from_mirror() {
  [ -n "${TOOLS_MIRROR_S3:-}" ] || return 1
  local base="${TOOLS_MIRROR_S3%/}/terragrunt/v${TERRAGRUNT_VERSION}"
  echo "Terragrunt: trying S3 mirror ${base}"
  aws s3 cp "${base}/terragrunt_linux_amd64" "$DL/terragrunt_linux_amd64" || return 1
  aws s3 cp "${base}/SHA256SUMS" "$DL/SHA256SUMS" 2>/dev/null || true
}
from_api() {
  local bin_id sums_id
  echo "Terragrunt: trying GitHub REST asset endpoint"
  fetch "${GH_REPO}/releases/tags/v${TERRAGRUNT_VERSION}" "$DL/release.json" || return 1
  bin_id=$(asset_id "$DL/release.json" terragrunt_linux_amd64)
  sums_id=$(asset_id "$DL/release.json" SHA256SUMS)
  [ -n "$bin_id" ] || return 1
  fetch_asset "$bin_id" "$DL/terragrunt_linux_amd64" || return 1
  if [ -n "$sums_id" ]; then fetch_asset "$sums_id" "$DL/SHA256SUMS" || true; fi
}
from_release_url() {
  echo "Terragrunt: trying github.com release download URL"
  fetch "https://github.com/gruntwork-io/terragrunt/releases/download/v${TERRAGRUNT_VERSION}/terragrunt_linux_amd64" \
    "$DL/terragrunt_linux_amd64" || return 1
}

if ! from_mirror && ! from_api && ! from_release_url; then
  die "every Terragrunt source failed for v${TERRAGRUNT_VERSION}."
fi
(
  cd "$DL"
  [ "$(head -c 4 terragrunt_linux_amd64 | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || die "terragrunt download is not a Linux executable"
  if [ -s SHA256SUMS ]; then
    grep -E '[[:space:]]terragrunt_linux_amd64$' SHA256SUMS | sha256sum -c -
  else
    echo "WARNING: no SHA256SUMS available; installing without checksum verification"
  fi
)
install -m 0755 "$DL/terragrunt_linux_amd64" /usr/local/bin/terragrunt

terraform -version
terragrunt --version
