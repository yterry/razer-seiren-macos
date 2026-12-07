#!/usr/bin/env bash
# scripts/release-version.sh - print the version a release workflow run builds.
#
# Usage: scripts/release-version.sh <event name> <ref name> <manual input>
#
# A pushed tag must be v followed by three dot-separated numbers, such as
# v1.6.0, the only form the app's update check reads as a release; any other
# tag stops the run here. A manual run builds the version it was given, and a
# pull request builds 0.0.0-pr.
set -euo pipefail

event=$1 ref=$2 input=$3

case "$event" in
  push)
    if [[ ! "$ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      echo "error: tag '$ref' is not a release tag; a release tag is v followed by three dot-separated numbers, such as v1.6.0" >&2
      exit 1
    fi
    echo "${ref#v}"
    ;;
  workflow_dispatch) echo "$input" ;;
  *) echo "0.0.0-pr" ;;
esac
