#!/bin/bash
# test_siege.sh — progressive load test for netio-zig HTTP server
# Starts the server, ramps from 10 to 10000 concurrent connections.
# Requires: ab (apache2-utils)

set -e

if ! command -v ab &>/dev/null; then
    echo "ab (Apache Bench) is not installed."
    echo "Install with: sudo apt install apache2-utils"
    exit 1
fi

# Raise fd limit for high concurrency stages
ulimit -n 65536 2>/dev/null || {
    echo "Warning: could not raise fd limit to 65536."
    echo "High concurrency stages (2000+) may fail."
    echo "Run: ulimit -n 65536"
}

GW=$(ip route show default | awk '{print $3}')
TOOL=./build/bin/netio-tool.exe
PORT=8080
URL="http://$GW:$PORT/health"
PIDS=""

cleanup() {
    for p in $PIDS; do kill $p 2>/dev/null; done
    wait 2>/dev/null
}
trap cleanup EXIT

echo "=== Starting HTTP Server on port $PORT ==="
$TOOL http-server -p $PORT &
PIDS="$PIDS $!"
sleep 2

# Verify server is up
HEALTH=$(curl -s $URL)
if [ "$HEALTH" != '{"status":"healthy"}' ]; then
    echo "FAIL: server did not start"
    exit 1
fi
echo "Server is up: $HEALTH"

# echo "=== Concurrent Response Verification ==="
# echo "--- Launching 100 parallel curl requests, capturing raw responses ---"
# mkdir -p /tmp/netio_test
# rm -f /tmp/netio_test/*.txt

# for i in $(seq 1 100); do
#     curl -s --max-time 5 -D /tmp/netio_test/hdr_$i.txt -o /tmp/netio_test/body_$i.txt http://$GW:$PORT/health &
# done
# wait

# MISMATCH=0
# for i in $(seq 1 100); do
#     BLEN=$(wc -c < /tmp/netio_test/body_$i.txt)
#     if [ "$BLEN" != "20" ]; then
#         MISMATCH=$((MISMATCH + 1))
#         echo "  MISMATCH request $i: body=$BLEN bytes"
#         echo "    Headers:"
#         cat /tmp/netio_test/hdr_$i.txt | head -10 | sed 's/^/      /'
#         echo "    Body (hex):"
#         xxd /tmp/netio_test/body_$i.txt | head -5 | sed 's/^/      /'
#     fi
# done
# echo "--- $MISMATCH mismatches out of 100 concurrent requests ---"
# rm -rf /tmp/netio_test

echo ""
echo "--- Pipelined (2 requests on one connection) ---"
(echo -ne "GET /health HTTP/1.1\r\nHost: $GW\r\n\r\nGET /health HTTP/1.1\r\nHost: $GW\r\nConnection: close\r\n\r\n") | nc -q 2 $GW $PORT
echo ""
echo "--- End verification ---"

echo ""
echo "============================================"
echo "  Progressive Siege Test"
echo "  Target: $URL"
echo "============================================"
echo ""

FAILED=0

run_stage() {
    local CONC=$1
    local REQS=$2
    local LABEL=$3

    echo "--- Stage: $LABEL ($CONC concurrent, $REQS total requests) ---"

    # Run ab, capture output
    OUTPUT=$(ab -n $REQS -c $CONC -r -s 5 $URL 2>&1)

    # Extract key metrics
    COMPLETE=$(echo "$OUTPUT" | grep "Complete requests:" | awk '{print $3}')
    FAIL=$(echo "$OUTPUT" | grep "Failed requests:" | awk '{print $3}')
    FAIL_DETAIL=$(echo "$OUTPUT" | grep -A1 "Failed requests:" | tail -1 | sed 's/^ *//')
    RPS=$(echo "$OUTPUT" | grep "Requests per second:" | awk '{print $4}')
    MEAN=$(echo "$OUTPUT" | grep "Time per request:" | head -1 | awk '{print $4}')
    P50=$(echo "$OUTPUT" | grep "50%" | awk '{print $2}')
    P95=$(echo "$OUTPUT" | grep "95%" | awk '{print $2}')
    P99=$(echo "$OUTPUT" | grep "99%" | awk '{print $2}')

    echo "  Completed: $COMPLETE / $REQS"
    echo "  Failed:    $FAIL  $FAIL_DETAIL"
    echo "  RPS:       $RPS"
    echo "  Mean:      ${MEAN}ms"
    echo "  p50:       ${P50}ms  p95: ${P95}ms  p99: ${P99}ms"

    # Check for failures
    if [ "$FAIL" != "0" ] && [ -n "$FAIL" ]; then
        echo "  *** FAILURES DETECTED ***"
        FAILED=1
    fi

    # Verify server is still alive
    ALIVE=$(curl -s --max-time 3 $URL 2>/dev/null || echo "DEAD")
    if [ "$ALIVE" != '{"status":"healthy"}' ]; then
        echo "  *** SERVER CRASHED OR STALLED ***"
        FAILED=1
        return 1
    fi
    echo "  Server alive: OK"
    echo ""

    # Brief pause between stages
    sleep 1
}

# Stage 1: Warmup
run_stage 10 1000 "Warmup (10c)"

# Stage 2: Light load
run_stage 50 5000 "Light (50c)"

# Stage 3: Moderate load
run_stage 100 10000 "Moderate (100c)"

# Stage 4: Heavy load
run_stage 250 25000 "Heavy (250c)"

# Stage 5: Stress
run_stage 500 50000 "Stress (500c)"

# Stage 6: High stress
run_stage 1000 100000 "High Stress (1000c)"

# Stage 7: Extreme
run_stage 2000 100000 "Extreme (2000c)"

# Stage 8: Peak
run_stage 5000 100000 "Peak (5000c)"

# Stage 9: Max
run_stage 10000 100000 "Max (10000c)"

echo "============================================"
if [ $FAILED -eq 0 ]; then
    echo "  ALL STAGES PASSED"
else
    echo "  SOME STAGES HAD FAILURES"
fi
echo "============================================"

# Final server stats
echo ""
echo "Final health check:"
curl -s $URL
echo ""


