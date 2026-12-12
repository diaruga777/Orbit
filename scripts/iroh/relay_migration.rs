use iroh::{Endpoint, RelayMode, endpoint::presets};
use iroh_relay::tls::CaTlsConfig;
use std::{sync::atomic::Ordering, time::Duration};
use tokio::time::{sleep, timeout};

#[tokio::test]
async fn queued_data_cannot_migrate_to_relay() {
    let (map, _, _server) = iroh::test_utils::run_relay_server().await.unwrap();
    let alpn = b"direct-migration-test";
    let bind = || async {
        Endpoint::builder(presets::Minimal)
            .alpns(vec![alpn.to_vec()])
            .ca_tls_config(CaTlsConfig::insecure_skip_verify())
            .relay_mode(RelayMode::Custom(map.clone()))
            .bind().await.unwrap()
    };
    let (a, b) = tokio::join!(bind(), bind());
    timeout(Duration::from_secs(40), async {
        tokio::join!(a.online(), b.online());
        let (left, right) = tokio::join!(
            async { a.accept().await.unwrap().await.unwrap() },
            async { b.connect(a.addr(), alpn).await.unwrap() }
        );
        for conn in [&left, &right] {
            while !conn.paths().iter().any(|p| p.is_ip() && p.is_selected()) {
                sleep(Duration::from_millis(30)).await;
            }
        }
        let mut send = left.open_uni().await.unwrap();
        let mut back = right.open_uni().await.unwrap();
        send.write_all(b"a").await.unwrap();
        back.write_all(b"b").await.unwrap();
        let mut at_right = right.accept_uni().await.unwrap();
        let mut at_left = left.accept_uni().await.unwrap();
        at_left.read_exact(&mut [0]).await.unwrap();
        at_right.read_exact(&mut [0]).await.unwrap();
        iroh::DROP_DIRECT.store(true, Ordering::SeqCst);
        send.write_all(&[1; 16384]).await.unwrap();
        back.write_all(&[2; 16384]).await.unwrap();
        for conn in [&left, &right] {
            while !conn.paths().iter().any(|p| p.is_relay() && p.is_selected()) {
                assert!(conn.close_reason().is_none());
                sleep(Duration::from_millis(30)).await;
            }
            conn.send_datagram(b"after migration".to_vec().into()).unwrap();
        }
        let window = Duration::from_secs(2);
        let (l, r, ld, rd) = tokio::join!(
            timeout(window, at_left.read_chunk(1)),
            timeout(window, at_right.read_chunk(1)),
            timeout(window, left.read_datagram()),
            timeout(window, right.read_datagram())
        );
        assert!(l.is_err() && r.is_err() && ld.is_err() && rd.is_err());
        assert!(left.close_reason().is_none() && right.close_reason().is_none());
    }).await.unwrap();
    tokio::join!(a.close(), b.close());
}
