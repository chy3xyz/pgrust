mod common;

use std::io::{Read, Write};
use std::net::TcpListener;
use std::thread;
use std::time::{Duration, Instant};

use common::*;

use pgrust_ha_supervisor::etcd::{b64_decode, b64_encode, Compare, EtcdClient, TxnOp, TxnRequest};
use pgrust_ha_supervisor::http::Endpoint;

fn http_client(urls: &[String], timeout_ms: u64, auth: Option<(String, String)>) -> EtcdClient {
    EtcdClient::new(urls, "", "", "", true, timeout_ms, auth).unwrap()
}

#[test]
fn etcd_client_lease_range_txn_json_shapes_and_chunked_keepalive() {
    let fake = FakeEtcd::start(None);
    let url = fake.url();
    let mut client = http_client(&[url], 1000, None);

    let lease = client.lease_grant(10).unwrap();
    assert!(lease > 0);
    let ttl = client.lease_keepalive(lease).unwrap();
    assert_eq!(ttl, 10);

    let prefix = "/pgrust/test/ha";
    let leader_key = format!("{prefix}/leader").into_bytes();
    let term_key = format!("{prefix}/term").into_bytes();
    let leader_value = br#"{"node_id":"n1","term":1,"lease_id":"101"}"#.to_vec();
    let txn = TxnRequest {
        compare: vec![
            Compare::create_revision(leader_key.clone(), 0),
            Compare::create_revision(term_key.clone(), 0),
        ],
        success: vec![
            TxnOp::Put {
                key: term_key.clone(),
                value: b"1".to_vec(),
                lease: None,
            },
            TxnOp::Put {
                key: leader_key.clone(),
                value: leader_value.clone(),
                lease: Some(lease),
            },
        ],
        failure: Vec::new(),
    };
    let resp = client.kv_txn(&txn).unwrap();
    assert!(resp.succeeded);
    assert!(resp.header_revision >= 1);

    // Failed CAS returns no succeeded flag; must parse as false.
    let conflict = client.kv_txn(&txn).unwrap();
    assert!(!conflict.succeeded);

    let range = client.kv_range(&leader_key).unwrap();
    assert_eq!(range.kvs.len(), 1);
    let kv = &range.kvs[0];
    assert_eq!(kv.key, leader_key);
    assert_eq!(kv.value, leader_value);
    assert!(kv.create_revision >= 1);
    assert_eq!(kv.mod_revision, kv.create_revision);
    assert_eq!(kv.lease, lease);

    // Value compare + delete/put txn.
    let txn2 = TxnRequest {
        compare: vec![Compare::value(leader_key.clone(), leader_value.clone())],
        success: vec![TxnOp::Put {
            key: leader_key.clone(),
            value: b"v2".to_vec(),
            lease: None,
        }],
        failure: Vec::new(),
    };
    assert!(client.kv_txn(&txn2).unwrap().succeeded);
    assert!(!client.kv_txn(&txn2).unwrap().succeeded);

    // Failed create==0 compare runs the delete op in failure[].
    let del2 = TxnRequest {
        compare: vec![Compare::create_revision(leader_key.clone(), 0)],
        success: vec![TxnOp::Put {
            key: format!("{prefix}/x").into_bytes(),
            value: b"x".to_vec(),
            lease: None,
        }],
        failure: vec![TxnOp::Delete {
            key: leader_key.clone(),
        }],
    };
    assert!(!client.kv_txn(&del2).unwrap().succeeded);
    let missing = client.kv_range(&leader_key).unwrap();
    assert!(missing.kvs.is_empty());

    client.lease_revoke(lease).unwrap();
    assert!(client.lease_keepalive(lease).is_err());

    // base64 helpers tolerate empty and reject garbage.
    assert_eq!(b64_encode(b""), "");
    assert_eq!(b64_decode("").unwrap(), b"");
    assert!(b64_decode("!!!not-base64!!!").is_err());
    let raw = b"hello world\x00\xff";
    assert_eq!(b64_decode(&b64_encode(raw)).unwrap(), raw);

    // Exact etcd header/int64-as-string parsing was exercised above; also
    // verify requests logged include our txn success/compare fields.
    let requests = fake.requests();
    assert!(requests.iter().any(|r| r.path == "/v3/lease/grant"));
    assert!(requests.iter().any(|r| r.path == "/v3/lease/keepalive"));
    assert!(requests.iter().any(|r| r.path == "/v3/kv/txn"
        && r.body
            .get("compare")
            .and_then(|v| v.as_array())
            .map(|a| a.len())
            .unwrap_or(0)
            == 2));
}

#[test]
fn etcd_client_auth_token_reuse_and_reauth() {
    let fake = FakeEtcd::start(Some(("root", "s3cret-pass")));
    let url = fake.url();
    let mut client = http_client(&[url], 1000, Some(("root".into(), "s3cret-pass".into())));
    let id = client.lease_grant(10).unwrap();
    assert!(id > 0);
    let auth_reqs = fake.count_requests("/v3/auth/authenticate");
    assert_eq!(auth_reqs, 1);
    let reqs = fake.requests();
    let grant = reqs.iter().find(|r| r.path == "/v3/lease/grant").unwrap();
    assert_eq!(grant.auth.as_deref(), Some("fake-etcd-token"));

    // Token rotation: server rejects old token (401); client re-authenticates
    // once and retries the request.
    fake.with_state(|s| s.token = "rotated-token".into());
    let id2 = client.lease_grant(10).unwrap();
    assert!(id2 > id);
    assert_eq!(fake.count_requests("/v3/auth/authenticate"), 2);

    // Wrong password fails without leaking the password in the error.
    let mut bad = http_client(
        &[fake.url()],
        1000,
        Some(("root".into(), "wrong-password-xyz".into())),
    );
    let err = bad.lease_grant(10).unwrap_err();
    assert!(!err.contains("wrong-password-xyz"), "{err}");
    assert!(
        err.contains("authentication failed") || err.contains("400"),
        "{err}"
    );
}

#[test]
fn etcd_client_failover_and_errors() {
    let healthy = FakeEtcd::start(None);
    let broken = FakeEtcd::start(None);
    broken.set_behavior(|b| b.fail_all_http500 = true);

    // Pick an unused local port by binding and dropping a listener.
    let dead_port = {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        l.local_addr().unwrap().port()
    };
    let dead_url = format!("http://127.0.0.1:{dead_port}");

    let urls = vec![dead_url.clone(), broken.url(), healthy.url()];
    let mut client = http_client(&urls, 1000, None);
    let id = client.lease_grant(10).unwrap();
    assert!(id > 0);
    assert!(client.lease_keepalive(id).unwrap() == 10);

    // 500 responses on all endpoints surface an aggregated error.
    let mut all_bad = http_client(&[broken.url()], 1000, None);
    assert!(all_bad.lease_grant(10).is_err());

    // Explicit opt-out of insecure HTTP is enforced in the HTTP endpoint parser
    // and client construction.
    assert!(Endpoint::parse("http://127.0.0.1:2379", false).is_err());
    assert!(Endpoint::parse("http://127.0.0.1:2379", true).is_ok());
    let refs = vec![dead_url.clone()];
    assert!(EtcdClient::new(&refs, "", "", "", false, 1000, None).is_err());
    assert!(
        Endpoint::parse("https://[::1]:2379", false)
            .unwrap()
            .host_header
            == "[::1]:2379"
    );
    assert!(Endpoint::parse("https://127.0.0.1", false).is_err());
    assert!(Endpoint::parse("https://127.0.0.1:0", false).is_err());
}

#[test]
fn etcd_client_malformed_or_truncated_json_fails_closed() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let body = br#"{"header":{"revision":"1"},"ID":"not-a-number"}"#;
            let head = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(body);
            let _ = stream.flush();
        }
    });
    let url = format!("http://{addr}");
    let mut client = http_client(&[url], 1000, None);
    assert!(client.lease_grant(10).is_err());
    handle.join().unwrap();

    // Truncated body / wrong length fails closed.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let _ = stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{\"ID\":\"1\"}");
            let _ = stream.flush();
        }
    });
    let mut client = http_client(&[format!("http://{addr}")], 1000, None);
    assert!(client.lease_grant(10).is_err());
    handle.join().unwrap();

    // Non-2xx etcd error JSON is surfaced with bounded text.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        if let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let body = br#"{"error":"etcdserver: requested lease not found","code":5,"message":"not found"}"#;
            let head = format!(
                "HTTP/1.1 404 Not Found\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            );
            let _ = stream.write_all(head.as_bytes());
            let _ = stream.write_all(body);
            let _ = stream.flush();
        }
    });
    let mut client = http_client(&[format!("http://{addr}")], 1000, None);
    let err = client.lease_grant(10).unwrap_err();
    assert!(err.contains("404") || err.contains("not found"), "{err}");
    handle.join().unwrap();

    // Connection timeout returns an error, bounded.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let handle = thread::spawn(move || {
        if let Ok((stream, _)) = listener.accept() {
            thread::sleep(Duration::from_millis(500));
            drop(stream);
        }
    });
    let start = Instant::now();
    let mut client = http_client(&[format!("http://{addr}")], 120, None);
    assert!(client.lease_grant(10).is_err());
    assert!(
        start.elapsed() < Duration::from_millis(450),
        "timeout not bounded: {:?}",
        start.elapsed()
    );
    handle.join().unwrap();
}
