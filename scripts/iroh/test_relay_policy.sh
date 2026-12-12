#!/bin/bash
# Host-only fault injection. Never link this copy of Iroh into either app.
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL https://static.crates.io/crates/iroh/iroh-1.0.2.crate -o iroh.crate
curl -fsSL https://static.crates.io/crates/noq-proto/noq-proto-1.0.1.crate -o noq.crate
shasum -a 256 -c <<'SUM'
5fca9b4b462c343ff88fc0af4096c186f939b602a0bc08723536ef2c31c93971  iroh.crate
aa6c890013591e709a3e45dd53501351b7e27e7ff3c7e9fc3dce43e300e7e9d3  noq.crate
SUM
tar xf iroh.crate
tar xf noq.crate
patch -s -d noq-proto-1.0.1 -p1 < "$scripts/iroh-direct.patch"
cp iroh-1.0.2/Cargo.lock .
cat > Cargo.toml <<'MANIFEST'
[package]
name = "direct-policy-tests"
version = "0.1.0"
edition = "2024"
[dependencies]
iroh = { path = "iroh-1.0.2", features = ["test-utils"] }
iroh-relay = { version = "=1.0.2", features = ["test-utils"] }
tokio = { version = "1", features = ["macros", "rt", "time"] }
[patch.crates-io]
noq-proto = { path = "noq-proto-1.0.1" }
MANIFEST
# Silently discard only direct packets, after QUIC has scheduled them.
cat >> iroh-1.0.2/src/lib.rs <<'RS'

/// Test-only direct path outage.
pub static DROP_DIRECT: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
RS
python3 - <<'PY'
from pathlib import Path
p = Path('iroh-1.0.2/src/socket/transports.rs')
src = p.read_text()
pos = src.index('        match network_path {', src.index('impl TransportsSender {'))
p.write_text(src[:pos] + '''        if matches!(network_path, FourTuple::Ip { .. })
            && crate::DROP_DIRECT.load(std::sync::atomic::Ordering::SeqCst) {
            return Poll::Ready(Ok(()));
        }
''' + src[pos:])
PY
mkdir tests
cp "$scripts"/relay_{policy,migration}.rs tests/
"${ORBIT_CARGO:-cargo}" test --tests -- --test-threads=1
