#!/usr/bin/env bash

# Test: Fluent Bit writing to versitygw with hive-style partitioned S3 paths
#
# Validates that Fluent Bit can write Arrow and Parquet blobs to versitygw
# using s3_key_format paths containing "=" (hive-style partitioning).
#
# This is the scenario that kubernetes-logs-datalake had to work around
# (using positional directories instead) due to SigV4 encoding differences.

set -euo pipefail

cd "$(dirname "$0")"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info()  { echo -e "${YELLOW}INFO${NC}: $1"; }
log_pass()  { echo -e "${GREEN}PASS${NC}: $1"; }
log_fail()  { echo -e "${RED}FAIL${NC}: $1"; }

ENDPOINT="http://127.0.0.1:7070"
ACCESS_KEY="testuser"
SECRET_KEY="testpassword"
REGION="us-east-1"
BUCKET="fluentbit-logs"
WAIT_SECONDS="${WAIT_SECONDS:-45}"

cleanup() {
  log_info "Stopping containers..."
  docker compose down -v 2>/dev/null || true
}
trap cleanup EXIT

# --- Start versitygw first ---
log_info "Building and starting versitygw..."
docker compose up --build -d versitygw

# --- Wait for versitygw to be ready ---
log_info "Waiting for versitygw to accept connections..."
for i in $(seq 1 20); do
  http_code=$(curl -s -o /dev/null -w "%{http_code}" "$ENDPOINT" 2>/dev/null || true)
  if [ "$http_code" = "403" ] || [ "$http_code" = "200" ] || [ "$http_code" = "404" ]; then
    break
  fi
  if [ "$i" -eq 20 ]; then
    log_fail "versitygw did not become ready"
    docker compose logs versitygw
    exit 1
  fi
  sleep 1
done
log_pass "versitygw is accepting connections"

# --- Create the bucket ---
export AWS_ACCESS_KEY_ID="$ACCESS_KEY"
export AWS_SECRET_ACCESS_KEY="$SECRET_KEY"
export AWS_DEFAULT_REGION="$REGION"

log_info "Creating bucket: $BUCKET"
aws s3 mb "s3://${BUCKET}" --endpoint-url "$ENDPOINT" 2>&1 || true

# --- Start fluentbit now that bucket exists ---
log_info "Starting fluentbit..."
docker compose up -d fluentbit

# --- Wait for fluentbit to write blobs ---
log_info "Waiting up to ${WAIT_SECONDS}s for fluentbit to flush objects..."
found=false
for i in $(seq 1 "$WAIT_SECONDS"); do
  object_count=$(aws s3api list-objects-v2 \
    --bucket "$BUCKET" \
    --endpoint-url "$ENDPOINT" \
    --query 'length(Contents)' \
    --output text 2>/dev/null || echo "0")
  if [ "$object_count" != "None" ] && [ "$object_count" != "0" ] && [ "$object_count" != "null" ]; then
    found=true
    break
  fi
  sleep 1
done

if [ "$found" != "true" ]; then
  log_fail "No objects written after ${WAIT_SECONDS}s"
  echo ""
  echo "--- fluentbit logs ---"
  docker compose logs fluentbit
  echo ""
  echo "--- versitygw logs ---"
  docker compose logs versitygw
  exit 1
fi

log_pass "Fluentbit wrote objects to versitygw ($object_count objects after ${i}s)"

# --- List all objects and validate hive-style paths ---
echo ""
log_info "Listing objects in s3://${BUCKET}/"
file_list=$(aws s3 ls "s3://${BUCKET}/" --recursive --endpoint-url "$ENDPOINT" 2>&1)
echo "$file_list"
echo ""

# Check for hive-style partition keys
if echo "$file_list" | grep -q "namespace="; then
  log_pass "Hive-style namespace= partition found in paths"
else
  log_fail "No namespace= partition found in paths"
fi

if echo "$file_list" | grep -q "pod="; then
  log_pass "Hive-style pod= partition found in paths"
else
  log_fail "No pod= partition found in paths"
fi

if echo "$file_list" | grep -q "container="; then
  log_pass "Hive-style container= partition found in paths"
else
  log_fail "No container= partition found in paths"
fi

# Check for both formats
parquet_count=$(echo "$file_list" | grep -c '\.parquet$' || true)
arrow_count=$(echo "$file_list" | grep -c '\.arrow$' || true)

if [ "$parquet_count" -gt 0 ]; then
  log_pass "Parquet files written: $parquet_count"
else
  log_fail "No .parquet files found"
fi

if [ "$arrow_count" -gt 0 ]; then
  log_pass "Arrow files written: $arrow_count"
else
  log_fail "No .arrow files found"
fi

# --- Verify we can read back an object ---
first_key=$(aws s3api list-objects-v2 \
  --bucket "$BUCKET" \
  --endpoint-url "$ENDPOINT" \
  --query 'Contents[0].Key' \
  --output text 2>/dev/null)

if [ -n "$first_key" ] && [ "$first_key" != "None" ]; then
  tmpfile=$(mktemp)
  if aws s3api get-object \
    --bucket "$BUCKET" \
    --key "$first_key" \
    --endpoint-url "$ENDPOINT" \
    "$tmpfile" >/dev/null 2>&1; then
    size=$(wc -c < "$tmpfile" | tr -d ' ')
    log_pass "Object readable: $first_key ($size bytes)"
  else
    log_fail "Could not read back object: $first_key"
  fi
  rm -f "$tmpfile"
fi

echo ""
echo "=== Fluent Bit hive-style partitioning test complete ==="
