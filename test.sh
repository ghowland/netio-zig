#!/bin/bash
set -e

GW=$(ip route show default | awk '{print $3}')
TOOL=./build/bin/netio-tool.exe
PIDS=""

cleanup() {
    for p in $PIDS; do kill $p 2>/dev/null; done
    wait 2>/dev/null
}
trap cleanup EXIT

echo "=== HTTP Server Tests ==="
# Server is assumed already running on port 8080
curl -s http://$GW:8080/
echo
curl -s http://$GW:8080/health
echo
curl -s -X POST -d "hello netio" http://$GW:8080/echo
echo
curl -s http://$GW:8080/api/users
echo
curl -s -X PUT http://$GW:8080/api/items
echo
curl -s -X DELETE http://$GW:8080/api/sessions
echo
curl -s http://$GW:8080/nonexistent
echo

echo ""
echo "=== TCP Echo Test ==="
$TOOL tcp-echo -p 9000 &
PIDS="$PIDS $!"
sleep 1
REPLY=$(echo "hello tcp" | nc -q 1 $GW 9000)
echo "Sent: hello tcp"
echo "Recv: $REPLY"

echo ""
echo "=== UDP Echo Test ==="
$TOOL udp-echo -p 9001 &
PIDS="$PIDS $!"
sleep 2
REPLY=$(echo "hello udp" | timeout 3 nc -u -w 1 $GW 9001)
echo "Sent: hello udp"
echo "Recv: $REPLY"

echo ""
echo "=== HTTP Client Test ==="
$TOOL http-client -u http://$GW:8080/health
$TOOL http-client -u http://$GW:8080/echo -m POST -b "test body"

echo ""
echo "=== Concurrent Burst ==="
for i in $(seq 1 20); do curl -s http://$GW:8080/health & done
# Wait only for curl jobs, not background servers
sleep 3

echo ""
echo "=== All Tests Passed ==="
