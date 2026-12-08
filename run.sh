#!/usr/bin/env bash
# Usage: bash run.sh [both|reproduce|verify]
set -euo pipefail
umask 077

mode=${1:-both}
case "$mode" in
  both|reproduce|verify) ;;
  *) echo "Usage: bash run.sh [both|reproduce|verify]" >&2; exit 2 ;;
esac

tf_version=1.17.2
release=6.50.0
patch=0.0.0-dev
commit=4f71a0125d17fc79f7d3e46c6239eff7e341761d
arn=arn:aws:odb:us-east-1:529088294447:odb-network/odbnet_7j8icr45j8
export AWS_PROFILE=${AWS_PROFILE:-Multicloud-Engineering-954780175099}
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1
unset TF_DATA_DIR TF_WORKSPACE TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_plan TF_CLI_ARGS_show

fail() { echo "$*" >&2; exit 1; }
command -v jq >/dev/null || fail "Install jq and rerun this script."
case "$(uname -s)" in
  Darwin) os=darwin ;; Linux) os=linux ;; *) fail "Use macOS or Linux." ;;
esac
case "$(uname -m)" in
  arm64|aarch64) arch=arm64 ;; x86_64|amd64) arch=amd64 ;; *) fail "Unsupported CPU: $(uname -m)" ;;
esac

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
cache=${ODBZ_CACHE_DIR:-"$script_dir/.tools"}
mkdir -p "$cache"
cache=$(cd -- "$cache" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/odbz-20797.XXXXXXXX")
tf="$cache/terraform-$tf_version-${os}_$arch"
echo "AWS profile: $AWS_PROFILE"
echo "Terraform configs, plans, and logs: $work"

# Install pinned tools only on the first run for this platform.
download() { curl --fail --silent --show-error --location --retry 3 "$1" -o "$2"; }
check_sha() {
  local actual
  actual=$(openssl dgst -sha256 "$1" | awk '{print $NF}')
  [[ -n "$2" && "$actual" == "$2" ]] || fail "Checksum verification failed for $1."
}
if [[ ! -x "$tf" ]]; then
  tf_zip="terraform_${tf_version}_${os}_${arch}.zip"
  base="https://releases.hashicorp.com/terraform/$tf_version"
  download "$base/$tf_zip" "$work/$tf_zip"
  download "$base/terraform_${tf_version}_SHA256SUMS" "$work/terraform.sha256"
  check_sha "$work/$tf_zip" "$(awk -v file="$tf_zip" '$2 == file { print $1 }' "$work/terraform.sha256")"
  unzip -q "$work/$tf_zip" terraform -d "$work"
  install -m 755 "$work/terraform" "$tf"
fi

release_mirror="$cache/released"
patch_mirror="$cache/$commit"
patch_dir="$patch_mirror/registry.terraform.io/hashicorp/aws/$patch/${os}_$arch"
build_patch() {
  local go_bin go_archive go_sha
  [[ ! -x "$patch_dir/terraform-provider-aws_v$patch" ]] || return 0
  echo "Building the patched provider from $commit. The first build can take several minutes."
  git init -q "$work/source"
  git -C "$work/source" fetch -q --depth=1 https://github.com/oracle-community/terraform-provider-aws.git "$commit"
  git -C "$work/source" checkout -q --detach FETCH_HEAD
  [[ "$(git -C "$work/source" rev-parse HEAD)" == "$commit" ]] || fail "Unexpected provider revision."

  go_bin=$(command -v go || true)
  if [[ -z "$go_bin" ]]; then
    go_archive="go1.27.4.$os-$arch.tar.gz"
    download 'https://go.dev/dl/?mode=json&include=all' "$work/go-releases.json"
    go_sha=$(jq -er --arg file "$go_archive" '.[] | .files[] | select(.filename == $file) | .sha256' "$work/go-releases.json")
    download "https://go.dev/dl/$go_archive" "$work/$go_archive"
    check_sha "$work/$go_archive" "$go_sha"
    tar -xzf "$work/$go_archive" -C "$work"
    go_bin="$work/go/bin/go"
  fi
  (cd "$work/source" && GOTOOLCHAIN=auto "$go_bin" build -o "$work/terraform-provider-aws" .)
  mkdir -p "$patch_dir"
  install -m 755 "$work/terraform-provider-aws" "$patch_dir/terraform-provider-aws_v$patch"
}

prepare() {
  local dir=$1 version=$2 mirror=$3 mirror_path
  mkdir -p "$dir"
  cat >"$dir/main.tf" <<HCL
terraform {
  required_version = "= $tf_version"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= $version"
    }
  }
}
provider "aws" {
  region              = "us-east-1"
  allowed_account_ids = ["954780175099"]
}
data "aws_odb_network" "shared" {
  id = "$arn"
}
output "network_arn" {
  value = data.aws_odb_network.shared.arn
}
output "network_tags" {
  value = data.aws_odb_network.shared.tags
}
HCL
  export TF_CLI_CONFIG_FILE="$dir/terraform.rc"
  echo 'disable_checkpoint = true' >"$TF_CLI_CONFIG_FILE"
  if [[ -d "$mirror/registry.terraform.io/hashicorp/aws/$version/${os}_$arch" ]]; then
    mirror_path=$(jq -Rn --arg path "$mirror" '$path')
    cat >>"$TF_CLI_CONFIG_FILE" <<HCL
provider_installation {
  filesystem_mirror {
    path = $mirror_path
  }
}
HCL
  fi
  "$tf" -chdir="$dir" init -input=false -no-color
  "$tf" -chdir="$dir" version
}

if [[ "$mode" != verify ]]; then
  dir="$work/released"
  prepare "$dir" "$release" "$release_mirror"
  status=0
  "$tf" -chdir="$dir" plan -input=false -no-color -out=repro.tfplan >"$dir/plan.log" 2>&1 || status=$?
  cat "$dir/plan.log"
  [[ "$status" == 1 ]] || fail "Expected the released plan to exit 1; got $status."
  diagnostic=$(tr '\n' ' ' <"$dir/plan.log" | tr -s ' ')
  [[ "$diagnostic" == *ListTagsForResource* ]] || fail "The plan failed before the expected tag read. See $dir/plan.log."
  case "$diagnostic" in
    *"ValidationException: The provided resource ARN is invalid."*|*AccessDenied*) ;;
    *) fail "Unexpected tag-read error. See $dir/plan.log." ;;
  esac
  echo "PASS: AWS provider $release reproduced the shared-network tag error."
fi

if [[ "$mode" != reproduce ]]; then
  build_patch
  dir="$work/patched"
  prepare "$dir" "$patch" "$patch_mirror"
  "$tf" -chdir="$dir" plan -input=false -no-color -out=verify.tfplan 2>&1 | tee "$dir/plan.log"
  grep -Fq 'Warning: Shared ODB network tags unavailable' "$dir/plan.log" || fail "Expected warning missing."
  "$tf" -chdir="$dir" show -json verify.tfplan >"$dir/plan.json"
  jq -e --arg arn "$arn" '
    .output_changes.network_arn.after == $arn and
    (.output_changes.network_tags | has("after") and .after == null and .after_unknown == false)
  ' "$dir/plan.json" >/dev/null || fail "Expected the shared network ARN and known null tags."
  echo "PASS: patched provider returned $arn, warned about unreadable tags, and returned tags = null."
fi
