#!/bin/bash
set -e

if ! command -v ab &>/dev/null; then
    echo "ab not installed. Run: sudo apt install apache2-utils"
    exit 1
fi

GW=$(ip route show default | awk '{print $3}')
PORT=${1:-8080}
URL="http://$GW:$PORT/health"

echo "Testing against $URL"
echo "Start the server in another terminal with:"
echo "  ./build/bin/netio-tool.exe http-server -p $PORT"
echo ""

# Verify server is up
HEALTH=$(curl -s --max-time 3 $URL)
if [ "$HEALTH" != '{"status":"healthy"}' ]; then
    echo "FAIL: server not responding at $URL"
    exit 1
fi
echo "Server is up."
echo ""

run_stage() {
    local CONC=$1
    local REQS=$2
    local LABEL=$3

    echo "--- $LABEL ($CONC concurrent, $REQS requests) ---"
    OUTPUT=$(ab -n $REQS -c $CONC -r -s 5 $URL 2>&1)

    COMPLETE=$(echo "$OUTPUT" | grep "Complete requests:" | awk '{print $3}')
    FAIL=$(echo "$OUTPUT" | grep "Failed requests:" | awk '{print $3}')
    FAIL_DETAIL=$(echo "$OUTPUT" | grep -A1 "Failed requests:" | tail -1 | sed 's/^ *//')
    RPS=$(echo "$OUTPUT" | grep "Requests per second:" | awk '{print $4}')
    MEAN=$(echo "$OUTPUT" | grep "Time per request:" | head -1 | awk '{print $4}')

    echo "  Complete: $COMPLETE  Failed: $FAIL  $FAIL_DETAIL"
    echo "  RPS: $RPS  Mean: ${MEAN}ms"

    if [ "$FAIL" != "0" ] && [ -n "$FAIL" ]; then
        echo "  *** FAILURES ***"
    fi
    echo ""
    sleep 1
}

run_stage 10 1000 "Warmup"
run_stage 50 5000 "Light"
run_stage 100 10000 "Moderate"
run_stage 250 25000 "Heavy"
run_stage 500 50000 "Stress"

echo "Done. Check the server terminal for BAD CL / PARTIAL WRITE / OUTBOUND FULL messages."

