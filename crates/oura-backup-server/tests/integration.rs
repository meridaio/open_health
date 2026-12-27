use std::io::Write;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use axum::body::{to_bytes, Body};
use axum::http::{header, Request, StatusCode};
use flate2::write::GzEncoder;
use flate2::Compression;
use oura_protocol::events::RingEvent;
use oura_store::storage::Store;
use rusqlite::Connection;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use tower::ServiceExt;

use oura_backup_server::config;
use oura_backup_server::server::{build_router, AppState};
use oura_backup_server::storage::{inspect_gzip_backup, BackupStore};

fn tmp_dir(label: &str) -> std::path::PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let p = std::env::temp_dir().join(format!("oura_backup_test_{label}_{nanos}"));
    std::fs::create_dir_all(&p).unwrap();
    p
}

fn make_sample_db_gz(dir: &std::path::Path, extra_workouts: usize) -> (Vec<u8>, String, String) {
    let db_path = dir.join("sample.sqlite");
    let _ = std::fs::remove_file(&db_path);
    {
        let store = Store::open(db_path.to_str().unwrap()).unwrap();
        store
            .insert_event(
                "GEN4-TEST-001",
                &RingEvent {
                    tag: 0x42,
                    name: "time_sync",
                    timestamp: 100,
                    body: vec![0],
                    decoded: Some(json!({ "unix_time": 1_750_000_000i64 })),
                },
            )
            .unwrap();
        store
            .insert_event(
                "GEN4-TEST-001",
                &RingEvent {
                    tag: 0x80,
                    name: "green_ibi_quality_event",
                    timestamp: 700,
                    body: vec![0],
                    decoded: Some(json!({ "hr_bpm": [145.0, 152.0] })),
                },
            )
            .unwrap();

        // Add app-owned personal_workouts table matching iOS WorkoutStore.swift
        let conn = Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS personal_workouts (
                id TEXT PRIMARY KEY,
                sport TEXT NOT NULL,
                start_unix REAL NOT NULL,
                end_unix REAL NOT NULL,
                duration_s REAL NOT NULL,
                distance_m REAL,
                elevation_gain_m REAL,
                pool_length_m REAL,
                laps INTEGER,
                stroke TEXT,
                notes TEXT,
                created_unix REAL NOT NULL
            );",
        )
        .unwrap();
        for i in 0..extra_workouts {
            conn.execute(
                "INSERT INTO personal_workouts (id, sport, start_unix, end_unix, duration_s, distance_m, created_unix)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                rusqlite::params![
                    format!("w-{i}"),
                    if i % 2 == 0 { "run" } else { "swim" },
                    1_750_000_000.0 + (i as f64) * 3600.0,
                    1_750_001_800.0 + (i as f64) * 3600.0,
                    1800.0,
                    5000.0,
                    1_750_001_805.0,
                ],
            )
            .unwrap();
        }
    }

    let raw_db = std::fs::read(&db_path).unwrap();
    let db_sha = hex::encode(Sha256::digest(&raw_db));

    let mut enc = GzEncoder::new(Vec::new(), Compression::default());
    enc.write_all(&raw_db).unwrap();
    let gz = enc.finish().unwrap();
    let gz_sha = hex::encode(Sha256::digest(&gz));
    (gz, gz_sha, db_sha)
}

#[tokio::test]
async fn init_tls_and_full_backup_restore_lifecycle() {
    let root = tmp_dir("lifecycle");
    let init = config::init_server(
        &root,
        "oura-backup.home.arpa",
        8443,
        &["192.168.1.50".to_string()],
        false,
    )
    .unwrap();
    let cert_pin = init.cert_sha256.clone().expect("self-signed init includes TLS pin");
    assert_eq!(cert_pin.len(), 64);
    assert_eq!(init.token.len(), 64);
    assert!(init.pairing_uri.starts_with("ourabackup://v1?url=https%3A%2F%2Foura-backup.home.arpa%3A8443"));

    // Verify generated TLS cert + key load cleanly into rustls ServerConfig.
    let _tls = config::load_tls_config(&init.cert_path, &init.key_path).unwrap();

    // Retention = 2 so we can verify pruning on upload #3.
    let store = BackupStore::new(root.clone(), 2).unwrap();
    let workouts_store = BackupStore::new_in_subdir(root.clone(), "workouts", 2).unwrap();
    let state = Arc::new(AppState::new(
        store,
        workouts_store,
        init.token.clone(),
        Some(cert_pin.clone()),
    ));
    let app = build_router(state, 64 * 1024 * 1024);

    // 1. Health endpoint works unauthenticated.
    let res = app
        .clone()
        .oneshot(Request::builder().uri("/v1/health").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let body = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
    let health_json: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(health_json["status"], "ok");
    assert_eq!(health_json["tls_pin"], cert_pin);

    // 2. Unauthorized list is rejected.
    let res = app
        .clone()
        .oneshot(Request::builder().uri("/v1/backups").body(Body::empty()).unwrap())
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::UNAUTHORIZED);

    let auth = format!("Bearer {}", init.token);

    // 3. Corrupt gzip payload is rejected with 400.
    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/backups")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::from(b"not a gzip sqlite file".to_vec()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::BAD_REQUEST);

    // 4. Upload 3 valid snapshots -> latest succeeds and retention keeps 2.
    let mut last_gz = Vec::new();
    let mut last_id = String::new();
    for count in 1..=3 {
        let (gz, gz_sha, db_sha) = make_sample_db_gz(&root, count);
        let res = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/backups")
                    .header(header::AUTHORIZATION, &auth)
                    .header("x-backup-sha256", &gz_sha)
                    .header("x-backup-db-sha256", &db_sha)
                    .header("x-device-id", "iphone-test")
                    .header("x-app-version", "0.1.3")
                    .body(Body::from(gz.clone()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(res.status(), StatusCode::CREATED);
        let bytes = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
        let meta: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(meta["event_count"], 2);
        assert_eq!(meta["workout_count"], count as i64);
        assert_eq!(meta["device_serial"], "GEN4-TEST-001");
        assert_eq!(meta["sha256"], gz_sha);
        assert_eq!(meta["db_sha256"], db_sha);
        last_id = meta["id"].as_str().unwrap().to_string();
        last_gz = gz;
    }

    // 5. List snapshots -> only 2 retained, newest first.
    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/v1/backups")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let list_json: Value =
        serde_json::from_slice(&to_bytes(res.into_body(), 1024 * 1024).await.unwrap()).unwrap();
    let snaps = list_json["snapshots"].as_array().unwrap();
    assert_eq!(snaps.len(), 2);
    assert_eq!(snaps[0]["id"], last_id);
    assert_eq!(snaps[0]["workout_count"], 3);

    // 6. Download latest and verify byte-for-byte equality.
    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/v1/backups/latest")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let downloaded = to_bytes(res.into_body(), 64 * 1024 * 1024).await.unwrap();
    assert_eq!(downloaded.as_ref(), last_gz.as_slice());

    // 7. CLI inspect verifies latest.sqlite.gz on disk.
    let report = inspect_gzip_backup(&root.join("snapshots/latest.sqlite.gz")).unwrap();
    assert_eq!(report.integrity.to_lowercase(), "ok");
    assert_eq!(report.event_count, 2);
    assert_eq!(report.workout_count, 3);

    // 8. Path traversal ID rejected with 400.
    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/v1/backups/..%2Fconfig%2Ftoken")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::BAD_REQUEST);

    // 9. Encrypted key-bundle PUT + GET round-trip.
    let bundle = json!({
        "version": 1,
        "kdf": "pbkdf2-hmac-sha256",
        "iterations": 310000,
        "salt_b64": "AAAA",
        "nonce_b64": "BBBB",
        "ciphertext_b64": "CCCC"
    })
    .to_string();
    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .method("PUT")
                .uri("/v1/key-bundle")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::from(bundle.clone()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);

    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/v1/key-bundle")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let fetched = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
    assert_eq!(std::str::from_utf8(&fetched).unwrap(), bundle);

    // 10. Standalone workouts.db (no `events` table) uploads & restores via /v1/workouts/backups.
    let w_db = root.join("workouts-only.sqlite");
    {
        let conn = Connection::open(&w_db).unwrap();
        conn.execute_batch(
            "CREATE TABLE personal_workouts (
                id TEXT PRIMARY KEY,
                sport TEXT NOT NULL,
                start_unix REAL NOT NULL,
                end_unix REAL NOT NULL,
                duration_s REAL NOT NULL,
                created_unix REAL NOT NULL
            );
            INSERT INTO personal_workouts VALUES ('swim-99', 'swim', 1750000000, 1750001800, 1800, 1750001805);",
        )
        .unwrap();
    }
    let raw_w = std::fs::read(&w_db).unwrap();
    let w_db_sha = hex::encode(Sha256::digest(&raw_w));
    let mut w_enc = GzEncoder::new(Vec::new(), Compression::default());
    w_enc.write_all(&raw_w).unwrap();
    let w_gz = w_enc.finish().unwrap();
    let w_gz_sha = hex::encode(Sha256::digest(&w_gz));

    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/workouts/backups")
                .header(header::AUTHORIZATION, &auth)
                .header("x-backup-sha256", &w_gz_sha)
                .header("x-backup-db-sha256", &w_db_sha)
                .body(Body::from(w_gz.clone()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::CREATED);
    let w_meta: Value =
        serde_json::from_slice(&to_bytes(res.into_body(), 1024 * 1024).await.unwrap()).unwrap();
    assert_eq!(w_meta["event_count"], 0);
    assert_eq!(w_meta["workout_count"], 1);

    let res = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/v1/workouts/backups/latest")
                .header(header::AUTHORIZATION, &auth)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(res.status(), StatusCode::OK);
    let w_dl = to_bytes(res.into_body(), 1024 * 1024).await.unwrap();
    assert_eq!(w_dl.as_ref(), w_gz.as_slice());

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn init_with_external_local_ca_cert_chain() {
    let root = tmp_dir("local_ca");

    // Simulate a user's local CA issuing a leaf certificate + fullchain PEM.
    let mut ca_params = rcgen::CertificateParams::new(vec![]).unwrap();
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let ca_key = rcgen::KeyPair::generate().unwrap();
    let ca_cert = ca_params.self_signed(&ca_key).unwrap();

    let leaf_params = rcgen::CertificateParams::new(vec!["oura.home.arpa".to_string()]).unwrap();
    let leaf_key = rcgen::KeyPair::generate().unwrap();
    let leaf_cert = leaf_params.signed_by(&leaf_key, &ca_cert, &ca_key).unwrap();

    let ext_dir = root.join("external-ssl");
    std::fs::create_dir_all(&ext_dir).unwrap();
    let fullchain_path = ext_dir.join("fullchain.pem");
    let key_path = ext_dir.join("privkey.pem");
    std::fs::write(&fullchain_path, format!("{}{}", leaf_cert.pem(), ca_cert.pem())).unwrap();
    std::fs::write(&key_path, leaf_key.serialize_pem()).unwrap();

    let vault = root.join("vault");
    let init = config::init_with_existing_cert(
        &vault,
        "oura.home.arpa",
        8443,
        &fullchain_path,
        &key_path,
        false,
        false,
    )
    .unwrap();

    // Must not generate self-signed cert/key inside vault/config, and pairing URI must omit pin.
    assert!(!config::cert_path(&vault).exists());
    assert!(!config::key_path(&vault).exists());
    assert!(config::token_path(&vault).exists());
    assert!(init.cert_sha256.is_none());
    assert!(!init.pairing_uri.contains("&pin="));
    assert!(init.pairing_uri.starts_with("ourabackup://v1?url=https%3A%2F%2Foura.home.arpa%3A8443&token="));

    // Confirm rustls loads the fullchain + key cleanly.
    let _tls = config::load_tls_config(&fullchain_path, &key_path).unwrap();

    // Re-running with include_pin=true preserves existing token and computes leaf pin.
    let init_pinned = config::init_with_existing_cert(
        &vault,
        "oura.home.arpa",
        8443,
        &fullchain_path,
        &key_path,
        true,
        false,
    )
    .unwrap();
    assert_eq!(init_pinned.token, init.token);
    assert_eq!(init_pinned.cert_sha256.as_ref().unwrap().len(), 64);
    assert!(init_pinned.pairing_uri.contains("&pin="));

    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn switching_from_self_signed_to_external_ca_never_prints_stale_pin() {
    let root = tmp_dir("switch_ca");
    // 1. Start as self-signed (creates config/cert.pem).
    let ss = config::init_server(&root, "oura.home.arpa", 8443, &[], false).unwrap();
    assert!(ss.cert_sha256.is_some());
    assert!(config::resolve_pairing_pin(&root, None, false, false)
        .unwrap()
        .is_some());

    // 2. Switch the same vault to an external local-CA cert.
    let mut ca_params = rcgen::CertificateParams::new(vec![]).unwrap();
    ca_params.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
    let ca_key = rcgen::KeyPair::generate().unwrap();
    let ca_cert = ca_params.self_signed(&ca_key).unwrap();
    let leaf_params = rcgen::CertificateParams::new(vec!["oura.home.arpa".to_string()]).unwrap();
    let leaf_key = rcgen::KeyPair::generate().unwrap();
    let leaf_cert = leaf_params.signed_by(&leaf_key, &ca_cert, &ca_key).unwrap();
    let ext_cert = root.join("ca-leaf.pem");
    let ext_key = root.join("ca-leaf.key");
    std::fs::write(&ext_cert, format!("{}{}", leaf_cert.pem(), ca_cert.pem())).unwrap();
    std::fs::write(&ext_key, leaf_key.serialize_pem()).unwrap();

    let switched = config::init_with_existing_cert(
        &root,
        "oura.home.arpa",
        8443,
        &ext_cert,
        &ext_key,
        false,
        false,
    )
    .unwrap();
    assert!(switched.cert_sha256.is_none());

    // Even though old config/cert.pem still exists on disk, print-pairing MUST NOT emit its pin.
    assert!(config::cert_path(&root).exists());
    assert_eq!(
        config::resolve_pairing_pin(&root, None, false, false).unwrap(),
        None
    );
    assert_eq!(
        config::resolve_pairing_pin(&root, Some(&ext_cert), false, false).unwrap(),
        None
    );
    // Explicit --pin-cert hashes the external cert, not the stale self-signed one.
    let explicit = config::resolve_pairing_pin(&root, Some(&ext_cert), true, false)
        .unwrap()
        .unwrap();
    assert_ne!(explicit, ss.cert_sha256.unwrap());

    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn unauthenticated_huge_upload_rejected_before_body_read_and_idle_conn_closes() {
    use oura_backup_server::server::{serve_http_with_limits, ServeLimits};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    let root = tmp_dir("socket_limits");
    let init = config::init_server(&root, "127.0.0.1", 0, &[], false).unwrap();
    let store = BackupStore::new(root.clone(), 2).unwrap();
    let workouts_store = BackupStore::new_in_subdir(root.clone(), "workouts", 2).unwrap();
    let state = Arc::new(AppState::new(
        store,
        workouts_store,
        init.token.clone(),
        None,
    ));
    let router = build_router(state, 256 * 1024 * 1024);

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let limits = ServeLimits {
        max_connections: 8,
        handshake_timeout: Duration::from_secs(2),
        header_read_timeout: Duration::from_millis(500),
        idle_timeout: Duration::from_millis(300),
    };
    let server_task = tokio::spawn(async move {
        let _ = serve_http_with_limits(listener, router, limits).await;
    });

    // 1. Send headers claiming a 100 MB body with NO Authorization token and send 0 body bytes.
    //    Because auth runs in middleware BEFORE body extraction, server must reply 401 immediately.
    let mut conn = TcpStream::connect(addr).await.unwrap();
    conn.write_all(
        b"POST /v1/backups HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 104857600\r\n\r\n",
    )
    .await
    .unwrap();
    let mut buf = [0u8; 512];
    let n = tokio::time::timeout(Duration::from_millis(400), conn.read(&mut buf))
        .await
        .expect("server must reject unauthenticated upload without waiting for 100MB body")
        .unwrap();
    let resp_str = std::str::from_utf8(&buf[..n]).unwrap();
    assert!(resp_str.starts_with("HTTP/1.1 401"), "unexpected response: {resp_str}");
    drop(conn);

    // 2. Open an idle TCP connection and send nothing -> server must close it within ~1s.
    let mut idle = TcpStream::connect(addr).await.unwrap();
    let mut drain = [0u8; 64];
    let res = tokio::time::timeout(Duration::from_secs(2), idle.read(&mut drain))
        .await
        .expect("idle connection should be closed by server timeout");
    assert!(
        matches!(res, Ok(0) | Err(_)),
        "expected EOF or reset on idle timeout, got {res:?}"
    );

    // 3. Verify staging directory is completely clean after failed/rejected operations.
    let staging_files: Vec<_> = std::fs::read_dir(root.join("snapshots/.staging"))
        .unwrap()
        .flatten()
        .collect();
    assert!(staging_files.is_empty(), "leftover staging files: {staging_files:?}");

    server_task.abort();
    let _ = std::fs::remove_dir_all(&root);
}

#[test]
fn full_disk_prunes_one_snapshot_at_a_time_during_uncompressed_verify() {
    use oura_backup_server::storage::UploadHeaders;

    let root = tmp_dir("full_disk_enospc");
    // Build a realistic SQLite DB whose uncompressed size is larger than its gzipped size.
    let (sample_gz, _, _) = make_sample_db_gz(&root, 40);
    let raw_len: u64 = {
        let mut dec = flate2::read::GzDecoder::new(sample_gz.as_slice());
        let mut sink = Vec::new();
        std::io::Read::read_to_end(&mut dec, &mut sink).unwrap();
        sink.len() as u64
    };
    let gz_len = sample_gz.len() as u64;
    assert!(raw_len > gz_len * 2, "uncompressed DB should be much larger than gzipped");

    // Budget sized so ~5 compressed snapshots + 1 uncompressed verification copy fit,
    // and the 6th+ uploads hit ENOSPC specifically during `decompress_and_verify`.
    let budget = gz_len * 5 + raw_len + 4096;
    let store = BackupStore::new(root.clone(), 90)
        .unwrap()
        .with_disk_budget_bytes(budget);

    for i in 1..=12 {
        let (gz, gz_sha, db_sha) = make_sample_db_gz(&root, 40 + (i % 3));
        let meta = store
            .store_backup(
                &gz,
                UploadHeaders {
                    expected_sha256: Some(gz_sha),
                    expected_db_sha256: Some(db_sha),
                    ..Default::default()
                },
            )
            .unwrap_or_else(|e| panic!("upload #{i} failed on constrained disk: {e}"));
        assert_eq!(meta.event_count, 2);
    }

    // Must have pruned one-at-a-time instead of wiping everything down to 1 snapshot.
    let retained = store.list_snapshots().unwrap();
    assert!(
        retained.len() >= 4,
        "expected >= 4 snapshots retained after one-at-a-time ENOSPC pruning, got {}",
        retained.len()
    );
    assert!(retained.len() < 12, "expected old snapshots to be pruned");

    // No leaked files in `.staging/`.
    let staging_files: Vec<_> = std::fs::read_dir(root.join("snapshots/.staging"))
        .unwrap()
        .flatten()
        .collect();
    assert!(staging_files.is_empty(), "leftover staging files: {staging_files:?}");

    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn slow_server_handler_exceeding_idle_timeout_still_completes() {
    use axum::extract::Extension;
    use axum::routing::get;
    use axum::Router;
    use oura_backup_server::server::{serve_http_with_limits, ConnectionActivity, ServeLimits};
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::{TcpListener, TcpStream};

    // Handler sleeps 900ms — 3x longer than the 300ms idle_timeout.
    let router = Router::new().route(
        "/v1/slow",
        get(|activity: Option<Extension<ConnectionActivity>>| async move {
            let _busy = activity.map(|Extension(a)| a.enter_processing());
            tokio::time::sleep(Duration::from_millis(900)).await;
            "processing-complete"
        }),
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let limits = ServeLimits {
        max_connections: 8,
        handshake_timeout: Duration::from_secs(2),
        header_read_timeout: Duration::from_millis(500),
        idle_timeout: Duration::from_millis(300),
    };
    let server_task = tokio::spawn(async move {
        let _ = serve_http_with_limits(listener, router, limits).await;
    });

    let mut conn = TcpStream::connect(addr).await.unwrap();
    conn.write_all(b"GET /v1/slow HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();

    let mut response = Vec::new();
    tokio::time::timeout(Duration::from_secs(3), conn.read_to_end(&mut response))
        .await
        .expect("slow response did not finish in time")
        .unwrap();
    let text = String::from_utf8_lossy(&response);
    assert!(text.starts_with("HTTP/1.1 200 OK"), "unexpected response: {text}");
    assert!(text.contains("processing-complete"), "missing body: {text}");

    server_task.abort();
}
