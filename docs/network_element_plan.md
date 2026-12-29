# Network Element Plan

## Purpose

netio-zig is a software data plane for stateful network elements on commodity PC hardware. A network element is a device whose job is to move, inspect, or transform packets between interfaces: a router, firewall, load balancer, DPI box, NAT gateway, or protocol gateway.

The library replaces the conventional stack of OS kernel networking, DPDK, libc, and OpenSSL with a single Zig package and an 11-function vtable driver interface. The same application code runs on a development laptop (Winsock or POSIX backend) and on a production appliance (ring-0 NIC backend) with zero code changes.

---

## Architecture

### Per-Core Forwarding Engine

Each physical CPU core runs an independent forwarding engine. No core touches another core's memory. No locks, no atomics, no shared state.

```
Physical Core 0: OS + management (interrupts, control plane, CLI)
Physical Core 1: NIC0 RX/TX queue 0 → NetIO instance 0 → arena 0
Physical Core 2: NIC0 RX/TX queue 1 → NetIO instance 1 → arena 1
Physical Core 3: NIC1 RX/TX queue 0 → NetIO instance 2 → arena 2
...
```

Each forwarding core runs a frame loop:

```
loop:
    collectInbound()     // read RX descriptors from this core's NIC queue
    for each flow:
        inspect / transform / route
        write to outbound ring of egress NIC's connection
    flushOutbound()      // post TX descriptors to NIC queue
    processControl()     // age flows, update counters
```

### Frame-to-Hardware Mapping

The four-phase frame loop maps directly onto NIC descriptor ring operations:

| Frame Phase        | NIC Operation                          |
|--------------------|----------------------------------------|
| `collectInbound`   | Read completed RX descriptors          |
| Worker phase       | Process packets in CPU                 |
| `flushOutbound`    | Post TX descriptors                    |
| `processControl`   | Reclaim completed TX descriptors, age flows |

A slow flow does not stall the frame. Its outbound data remains in the ring buffer and flushes on the next frame's `flushOutbound` call. The main thread proceeds with flush and control for all other flows on schedule.

---

## Memory Model

### Bump Arena Per Core

Each forwarding core owns a bump arena that holds its connection table, ring buffers, and flow state. The arena replaces the current fixed-size connection array.

Properties:
- Allocated after thread pinning, so the OS maps pages on the local NUMA node (first-touch policy).
- Grows by resizing in place when the flow table needs more entries.
- Stays resident after shrinking. No free, no fragmentation, no allocator overhead.
- One pointer bump per allocation. No free path, no GC.

The connection count is no longer a compile-time constant. The arena grows to accommodate the actual flow count on each core.

### NUMA Awareness Without a NUMA Library

NUMA locality is automatic:

1. `thread_pinning.init()` discovers physical cores and their topology.
2. Each forwarding thread is pinned to a physical core's primary logical CPU.
3. The bump arena is allocated after pinning.
4. The OS maps arena pages on the local NUMA node (first-touch policy).
5. The NIC queue assigned to this core is on the same PCIe root complex as the NUMA node.

No libnuma, no hugepage configuration, no EAL parameters.

---

## Thread Pinning

The thread pinning module (`thread_pinning.zig`) discovers the physical core topology at runtime and places threads on true physical cores, never on hyperthread siblings that share an execution pipeline.

### Topology Discovery

The only authority for physical-core topology is the OS:
- **Windows:** `GetLogicalProcessorInformationEx(RelationProcessorCore)` returns one record per physical core. Each record's `GROUP_AFFINITY.Mask` is the set of logical CPUs sharing that physical core. The primary is the lowest set bit.
- **Linux:** `/sys/devices/system/cpu/cpuN/topology/thread_siblings_list` gives the sibling set. The primary is the lowest-numbered sibling.
- **Generic fallback:** Every logical CPU is treated as its own physical core. Best-effort only.

Logical CPU numbering is not portable. Intel typically interleaves (sibling = N + physical_core_count), AMD and Hyper-V use adjacent pairs. The pinning module reads the mask and never assumes a numbering scheme.

### Placement Rules

| Thread              | Physical Core                     | Rationale                                      |
|---------------------|-----------------------------------|-------------------------------------------------|
| OS + management     | Core 0 primary                    | Interrupts and DPCs land on core 0 by default   |
| Forwarding engine N | Core N+1 primary                  | One NIC queue per core, pinned after discovery   |
| Bulk workers        | Unpinned                          | OS scheduler uses remaining cores with live load |

Each forwarding thread is pinned to a true physical core. No two forwarding threads share a physical core. Hyperthreaded siblings of forwarding cores are left idle or used by the OS for background work.

---

## DMA Paths

Two forwarding modes per flow, chosen at runtime:

### NIC-to-NIC (DMA Direct)

The packet stays in device memory. The RX descriptor from the ingress NIC is rewritten as a TX descriptor for the egress NIC, pointing at the same physical address. The CPU reads only the descriptor (64 bytes), not the packet data.

Use case: L2/L3 forwarding decisions that need only header fields already in descriptor metadata (RSS hash, VLAN tag, packet type). Most traffic in a router or bridge.

### NIC-to-CPU-to-NIC (Deep Inspection)

The RX descriptor points into the core's local arena. DMA fills the arena buffer directly. The CPU reads the packet, runs the stateful processing pipeline (TCP reassembly, HTTP parsing, DPI, TLS inspection). The result is written to an outbound arena buffer. The TX descriptor points at that outbound buffer. DMA sends it to the egress NIC.

Use case: Flagged flows in a firewall, HTTP routing decisions in a load balancer, protocol transformation in a gateway.

### Per-Flow Selection

The forwarding decision for each flow determines which path it takes. A firewall might DMA-direct most traffic and pull only flagged flows into CPU memory for inspection. A load balancer might DMA-direct health checks and inspect HTTP requests for routing decisions. The path selection is a property of the flow entry in the connection table.

---

## Platform Backend (11-Function Vtable)

The entire platform-specific surface is 11 non-blocking functions:

| Function           | Purpose                                           |
|--------------------|---------------------------------------------------|
| `socket`           | Create a socket or descriptor                      |
| `setNonblocking`   | Set non-blocking mode                              |
| `bind`             | Bind to a local address                            |
| `listen`           | Start accepting connections                        |
| `accept`           | Non-blocking accept                                |
| `connect`          | Non-blocking outbound connect                      |
| `send`             | Non-blocking send                                  |
| `recv`             | Non-blocking receive                               |
| `sendTo`           | Non-blocking UDP send to address                   |
| `recvFrom`         | Non-blocking UDP receive with sender address       |
| `close`            | Close a socket or descriptor                       |

### Backend Implementations

| Backend          | Target                     | Mechanism                     |
|------------------|----------------------------|-------------------------------|
| `backend_posix`  | Linux, macOS (dev/test)    | `std.posix` syscalls          |
| `backend_winsock`| Windows (primary target)   | `ws2_32.dll` direct, no libc  |
| `backend_stub`   | Unit tests                 | Loopback ring buffers         |
| Ring-0 NIC       | Production appliance       | NIC descriptor ring access    |

### Future: Vtable Extensions for Hardware Offload

The current 11-function interface does not expose hardware offload capabilities. Future extensions:

| Function              | Purpose                                                |
|-----------------------|--------------------------------------------------------|
| `forward`             | Move descriptor from RX queue to TX queue (DMA direct) |
| `get_offload_caps`    | Query NIC offload capabilities                          |
| `set_offload`         | Enable/disable checksum, TSO/LRO, VLAN offload         |
| `get_rx_metadata`     | Read RSS hash, packet type from descriptor              |

These are additive. Existing backends return "not supported" for functions they do not implement. The core library checks capabilities and falls back to software processing.

---

## Protocol Stack

All protocols are pure Zig, zero external dependencies, running in the same frame loop as the driver.

### Current (v0.1)

| Protocol        | Status   | Purpose in Network Element                    |
|-----------------|----------|-----------------------------------------------|
| TCP             | Working  | Stateful flow tracking, connection management |
| UDP             | Working  | DNS forwarding, stateless protocols           |
| HTTP/1.1 parser | Working  | L7 load balancing, URL-based routing          |
| HTTP router     | Working  | Management API on the element itself          |
| HTTP client     | Working  | Health checks to upstream servers             |
| DNS (A/AAAA)    | Working  | Destination resolution                        |
| ICMP            | Working  | Ping, traceroute, path MTU discovery          |

### Planned

| Protocol        | Source                          | Purpose                                       |
|-----------------|---------------------------------|-----------------------------------------------|
| TLS 1.3         | Separate Zig package, no OpenSSL, no libc | TLS inspection, HTTPS load balancing  |
| ARP             | To implement                    | L2 forwarding, MAC table management           |
| IPv6            | Address parsing not yet done    | Dual-stack forwarding                         |

---

## Comparison with DPDK

| Aspect                    | netio-zig                                      | DPDK                                              |
|---------------------------|------------------------------------------------|---------------------------------------------------|
| Driver interface          | 11 functions                                   | ~50 PMD functions + device ops struct              |
| Language                  | Zig (no libc)                                  | C (libc, libnuma, hugepages)                       |
| NUMA awareness            | Implicit (pin then allocate)                   | Explicit (libnuma, socket ID, mempool per socket)  |
| NIC queue assignment      | Direct (vtable per queue)                      | EAL + rte_eth_rx_queue_setup                       |
| DMA buffer management     | Bump arena (resize, never free)                | mbuf mempool (fixed count, refcount)               |
| NIC-to-NIC forwarding     | Descriptor rewrite (zero CPU-memory copy)      | rte_eth_tx_burst with mbuf (one refcount bump)     |
| Flow table                | Connection array in arena                      | rte_hash or rte_flow                               |
| Built-in protocol stack   | TCP, UDP, HTTP, DNS, ICMP, TLS (incoming)      | None (bring your own or use F-Stack/VPP)           |
| Build system              | `zig build`                                    | autotools/meson + C compiler + pkg-config          |
| Dependencies              | Zero                                           | ~40 libraries                                      |
| Driver integration effort | Weekend project                                | Month-long integration                             |

---

## Target Deployments

### Stateful Network Elements

Devices that need TCP reassembly, application-layer inspection, or protocol-aware processing on commodity PCs with direct NIC access:

- **Firewall:** DMA-direct most traffic, pull flagged flows into CPU for DPI.
- **Load balancer:** Inspect HTTP requests for routing, DMA-direct health checks.
- **NAT gateway:** Rewrite headers in CPU, forward modified packets via DMA.
- **Protocol gateway:** Terminate one protocol, emit another (e.g., MQTT to HTTP).
- **DPI appliance:** Full packet inspection with TLS decryption on selected flows.

### Hardware Profile

A PC tuned for packet processing:

- 2–16 physical cores (not hyperthreads)
- 2+ NICs with multi-queue RSS support
- BIOS set for performance (no C-states, no frequency scaling)
- `isolcpus` on Linux to keep OS scheduler off forwarding cores
- Core 0 reserved for OS and management

### Scale Targets

- 10K–100K concurrent stateful flows per core (arena-sized at runtime)
- Line-rate forwarding on DMA-direct path (limited by NIC and PCIe bandwidth)
- Near-line-rate on deep inspection path (limited by CPU processing per packet)

---

## Development Workflow

The same application binary runs on three targets without code changes:

| Phase       | Backend          | Environment                              |
|-------------|------------------|------------------------------------------|
| Unit test   | `backend_stub`   | No OS sockets, loopback ring buffers     |
| Dev/debug   | `backend_winsock` or `backend_posix` | Windows laptop or Linux VM |
| Production  | Ring-0 NIC       | Appliance hardware with direct NIC access|

The vtable is selected at initialization. All protocol logic, flow tables, and application code are identical across all three phases.

---

## File Structure (Planned)

```
netio-zig/
├── src/
│   ├── root.zig                Library entry, public exports
│   ├── address.zig             IP address and URL parsing
│   ├── ring_buffer.zig         Fixed-capacity SPSC ring buffer
│   ├── bump_arena.zig          Per-core bump allocator (planned)
│   ├── backend.zig             Platform backend vtable
│   ├── backend_posix.zig       Linux/macOS backend
│   ├── backend_winsock.zig     Windows backend
│   ├── backend_stub.zig        Loopback test backend
│   ├── backend_nic.zig         Ring-0 NIC backend (planned)
│   ├── connection.zig          Per-connection state
│   ├── net_io.zig              Core frame loop and connection table
│   ├── protocol.zig            Message framing
│   ├── http.zig                HTTP/1.1 parser and serializer
│   ├── http_router.zig         Method+path route dispatch
│   ├── http_client.zig         Outbound HTTP client
│   ├── tcp.zig                 TCP convenience wrappers
│   ├── udp.zig                 UDP convenience wrappers
│   ├── dns.zig                 DNS query builder and parser
│   ├── icmp.zig                ICMP echo and traceroute
│   ├── thread_pinning.zig      Physical-core topology and thread placement
│   ├── dma.zig                 DMA path selection and descriptor management (planned)
│   └── flow_table.zig          Per-core flow lookup and aging (planned)
├── standalone/
│   ├── main.zig                CLI tool entry point
│   └── cli.zig                 Argument parser
├── examples/
│   └── thread_integration.zig  ThreadContext integration pattern
└── docs/
    ├── tech_spec.md            Technical specification
    ├── api.md                  API reference
    └── network_element_plan.md This document
```

---

## Design Principles

1. **No OS networking dependencies.** The OS provides core assignment and page allocation. Everything else — protocol stack, flow tables, buffer management — is in the library.
2. **No async, no callbacks, no continuations.** Frame-batched pull model only.
3. **No allocations in the hot path.** Bump arena is pre-sized. Ring buffers are pre-allocated. The forwarding loop does zero allocator calls.
4. **Portable by construction.** Same application code on dev laptop and production appliance. Only the 11-function vtable changes.
5. **All errors are return values.** No catch, no panic in the forwarding path.
6. **Per-core isolation.** Each core owns its arena, its NIC queue, and its flow table. No shared mutable state between cores.
7. **Zero external dependencies.** No libc, no OpenSSL, no NUMA library, no C toolchain. One Zig package, one `zig build`, one static binary.
