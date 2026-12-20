#!/usr/bin/env bash
# OLM 릴리스 매니페스트(crds.yaml, olm.yaml)를 받아 각 릴리스 디렉터리에 덮어쓴다.
# 사용법: ./02-components/olm/update.sh v0.46.0
set -euo pipefail

version="${1:?usage: $0 <version, e.g. v0.46.0>}"
dir="$(cd "$(dirname "$0")" && pwd)"
url="https://github.com/operator-framework/operator-lifecycle-manager/releases/download/${version}"

curl -fsSL -o "${dir}/olm-crds/crds.yaml" "${url}/crds.yaml"
curl -fsSL -o "${dir}/olm/olm.yaml" "${url}/olm.yaml"
echo "${version}" > "${dir}/VERSION"
echo "Updated OLM manifests to ${version}"
