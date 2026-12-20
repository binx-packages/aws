#!/bin/sh
# Runs the package's tests with coverage: ./test.sh [binx test arguments]
#
# No AWS account is needed: pretend servers play STS, IAM Identity
# Center (SSO), the container and EC2 credential endpoints, and AWS's
# JSON APIs. Signing is checked against AWS's own published examples.
set -eu
cd "$(dirname "$0")"
binx test --coverage --min 100 "$@"
