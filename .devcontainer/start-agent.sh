#!/usr/bin/env bash
set -e
cd "$(dirname "$0")/.."
mkdir -p .logs
if ! pgrep -f '[d]eploy-agent.py' >/dev/null; then
  nohup env EXPECTED_GITHUB_USER="ayush-ojha-1997" python3 ./deploy-agent.py > .logs/deploy-agent.log 2>&1 &
fi
