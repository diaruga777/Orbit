# Orbit connection and remote installation audit

Reviewed revision `7e4273b` on 13 December 2026. Findings describe the source and local tests. No installation on a physical phone was attempted.

## Follow-up

The changes are in place. The native bridge now cancels stalled waits. Orbit
shares discovery failures, prefers authenticated routes and uses bounded long
polls. Interrupted polls retry within the lease. A new signed phone proof
renews the hard deadline for the transfer. A paired phone checks its tunnel
before choosing the Mac route. See [architecture](architecture.md) for the
limits and recovery behavior.

Synthetic checks passed for interrupted polls during transfer and after
handoff, an installation at second 890, replay and expiry, native timeouts,
and the private relay migration fixture. The remote installation variant
built for iOS Simulator. Physical acceptance on separate networks is still
outstanding.

## Original findings

1. **A missed control poll can cut off an active installation.** In `Sources/OrbitCore/CodePhoneReverseRuntime.swift:55–83`, any poll error calls `stop()`, which cancels every flow and closes all streams. This can lose the receipt even while the signed build stream is healthy. The Mac also retires the entire readiness session after 900 seconds from enrollment, closing active streams (`Sources/OrbitMac/CodeReverseFlowHub.swift:49,132–141`). A transfer starting at minute 14 can have less than a minute left. Renew readiness before admitting work near expiry. Retry transient poll errors with increasing delays within the current lease. Keep revocation, route changes, invalid proofs and expiry fail-closed. Test a dropped poll during upload and immediately after handoff, and start a transfer at second 890 with a fake clock.
2. **The Iroh deadlines can overrun.** Both projects use the same `scripts/iroh/IrohDirectConnection.swift:52–63`. Swift waits for cancelled task-group children. The generated UniFFI bridge polls the Rust future via a continuation without a cancellation handler. A stale cached address, a relay hint and discovery may run serially before Tailscale (`Sources/OrbitTransport/OrbitDumbpipe.swift:66–87`). Enforce the deadline in Rust or explicitly cancel the underlying future. Bound inbound handshakes and the first stream as well. The accept loop at lines 96–109 starts its path watchdog only after `acceptBi()` completes.
3. **A saved Apple pairing can silently take the legacy route.** The opt-in phone checks whether its tunnel is already connected when opening a window (`Apps/Orbit/OrbitPhoneConnection.swift:43–77`). Pairing and manual checks start it, but readiness does not. A disconnected tunnel selects the older Wi-Fi service path. A successful legacy readiness session can stay there after the tunnel reconnects. Surface which path is ready, re-evaluate on VPN changes and make recovery explicit. Check the intended Mac route again after starting the tunnel, especially if relying on a separate Tailscale VPN.
4. **Idle readiness creates repeated connections.** The poll loop sleeps 500 ms after each response, potentially approaching 120 polls per minute. Each request starts at the first LAN candidate and opens a fresh connection (`Apps/Orbit/OrbitPhoneConnection.swift:234–268`). Remote Wi-Fi can pay for dead LAN probes repeatedly. Each Iroh dial can involve public coordination, though a dial count is not a relay count. Prefer a bounded long poll below the 60-second lease, reuse the last authenticated route until network change or failure, and coalesce failed discovery attempts per peer. Keep installation and control streams separate.

## Iroh boundary

Automatic orders LAN, Iroh, then configured alternatives. The N0 preset and relay hints allow discovery, QUIC setup and path control through Iroh infrastructure. The pinned native patch blocks STREAM and DATAGRAM emission on synthetic paths, including retransmission. The Swift watcher closes on loss of selected IP. No explicit Iroh application relay fallback was found. This still uses public services. Tailscale and private Syncthing relay modes have separate policies.

The patch identifies synthetic paths by a fixed IPv6 prefix. Gate upgrades on a private relay-only test and an established direct transfer forced to lose IP connectivity with outstanding data in both directions. Verify no additional application bytes arrive via relay. The existing Rust fixture covers relay-only setup, without migration. If even coordination traffic is unacceptable, disable N0 and relay hints and supply independently discovered direct addresses.

## Separate Wi-Fi acceptance

The generic iOS destination allows retained builds without a live Xcode device. Orbit stamps and verifies the build number, signs on Mac, binds a fresh reverse stream to the enrolled phone key, checks archive length and SHA-256 before handoff and checks the Apple device ID and installed bundle, version and build. A lost receipt after handoff is uncertain. Retry the retained revision and check Apple's installed revision first. Orbit itself cannot use this path to replace its own forwarding app.

The phone-local route requires the opt-in `project.remote-install.yml` variant, iOS 27+, Network Extension provisioning, phone enrollment and Apple pairing. The normal build does not include that tunnel. On two separate Wi-Fi networks, test a first install, blocked UDP with and without an independent route, tunnel restart, a dropped poll, a lost receipt and an expired readiness window. Verify installed revision on the intended phone and no duplicate install after acknowledgement loss. Repeat with the phone locked or backgrounded and check that the job remains recoverable.

## Original audit verification

Forty selected Swift tests passed, including reverse flow proof and replay checks, signed archive integrity, exact revision readback using fixtures, lease expiry, installation handoff and a large direct Iroh reply. Both Apple-adapter Go packages passed race tests. A loopback test in Luna with the identical macOS Iroh archive and Swift helper exceeded a 700 ms deadline and returned only at explicit endpoint shutdown after 3.002 seconds. The dropped-poll and late-session findings come from control flow review. No live public relay test, Rust rebuild or physical cross-network test was performed.
