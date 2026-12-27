#!/bin/bash
set -euxo pipefail
GH_RUNNER_VERSION=$1
TARGETPLATFORM=$2

export TARGET_ARCH="x64"
if [[ $TARGETPLATFORM == "linux/arm64" ]]; then
  export TARGET_ARCH="arm64"
fi
curl -L "https://github.com/actions/runner/releases/download/v${GH_RUNNER_VERSION}/actions-runner-linux-${TARGET_ARCH}-${GH_RUNNER_VERSION}.tar.gz" > actions.tar.gz
tar -zxf actions.tar.gz
rm -f actions.tar.gz
bash ./bin/installdependencies.sh
mkdir -p /_work

# The layout self-update leaves behind, so an update only swaps two symlinks. With real
# folders it copies them out of the image first; on a busy host that outlasts run-helper.sh's
# 30 s wait, and a container stopped halfway has no bin/ and never starts again.
for dir in bin externals; do
  mv "$dir" "$dir.$GH_RUNNER_VERSION"
  ln -s "/actions-runner/$dir.$GH_RUNNER_VERSION" "$dir"
done
