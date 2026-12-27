use std::net::SocketAddr;
use std::sync::Arc;

use anyhow::{Context, Result};
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Path, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use hyper::body::Incoming;
use hyper_util::rt::{TokioExecutor, TokioIo};
use hyper_util::server::conn::auto::Builder as AutoBuilder;
use serde_json::json;
use subtle::ConstantTimeEq;
use tokio::net::TcpListener;
use tokio_rustls::TlsAcceptor;
use tower::Service;

use crate::storage::{BackupStore, UploadHeaders};

pub struct AppState {
    pub store: BackupStore,
    pub workouts_store: BackupStore,
    pub bearer_token: String,
    pub cert_sha256: Option<String>,
}

pub fn build_router(state: Arc<AppState>, max_upload_bytes: usize) -> Router {
    Router::new()
        .route("/v1/health", get(health))
        .route("/v1/backups", get(list_backups).post(upload_backup))
        .route("/v1/backups/:id", get(download_backup))
        .route(
            "/v1/workouts/backups",
            get(list_workout_backups).post(upload_workout_backup),
        )
        .route("/v1/workouts/backups/:id", get(download_workout_backup))
        .route("/v1/key-bundle", get(get_key_bundle).put(put_key_bundle))
        .layer(DefaultBodyLimit::max(max_upload_bytes))
        .with_state(state)
}

fn check_auth(headers: &HeaderMap, expected: &str) -> Result<(), Response> {
    let provided = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer "))
        .unwrap_or("");
    let a = provided.as_bytes();
    let b = expected.as_bytes();
    if a.len() == b.len() && bool::from(a.ct_eq(b)) {
        Ok(())
    } else {
        Err((
            StatusCode::UNAUTHORIZED,
            Json(json!({ "error": "unauthorized" })),
        )
            .into_response())
    }
}

fn header_str(headers: &HeaderMap, name: &str) -> Option<String> {
    headers
        .get(name)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

async fn health(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({
        "status": "ok",
        "service": "oura-backup-server",
        "version": env!("CARGO_PKG_VERSION"),
        "tls_pin": state.cert_sha256,
    }))
}

async fn list_backups(State(state): State<Arc<AppState>>, headers: HeaderMap) -> Response {
    list_from(&state.store, &headers, &state.bearer_token)
}

async fn list_workout_backups(State(state): State<Arc<AppState>>, headers: HeaderMap) -> Response {
    list_from(&state.workouts_store, &headers, &state.bearer_token)
}

fn list_from(store: &BackupStore, headers: &HeaderMap, bearer: &str) -> Response {
    if let Err(resp) = check_auth(headers, bearer) {
        return resp;
    }
    match store.list_snapshots() {
        Ok(snapshots) => Json(json!({ "snapshots": snapshots })).into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn upload_backup(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    upload_to(state, false, headers, body).await
}

async fn upload_workout_backup(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    upload_to(state, true, headers, body).await
}

async fn upload_to(
    state: Arc<AppState>,
    is_workouts: bool,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if let Err(resp) = check_auth(&headers, &state.bearer_token) {
        return resp;
    }

    let upload_headers = UploadHeaders {
        expected_sha256: header_str(&headers, "x-backup-sha256"),
        expected_db_sha256: header_str(&headers, "x-backup-db-sha256"),
        device_id: header_str(&headers, "x-device-id"),
        app_version: header_str(&headers, "x-app-version"),
        schema_version: header_str(&headers, "x-schema-version"),
    };

    let state_clone = Arc::clone(&state);
    let result = tokio::task::spawn_blocking(move || {
        let target = if is_workouts {
            &state_clone.workouts_store
        } else {
            &state_clone.store
        };
        target.store_backup(&body, upload_headers)
    })
    .await;

    match result {
        Ok(Ok(meta)) => {
            tracing::info!(
                vault = if is_workouts { "workouts" } else { "ring" },
                id = %meta.id,
                compressed_bytes = meta.compressed_bytes,
                db_bytes = meta.db_bytes,
                events = meta.event_count,
                workouts = meta.workout_count,
                "stored backup snapshot"
            );
            (StatusCode::CREATED, Json(meta)).into_response()
        }
        Ok(Err(e)) => {
            tracing::warn!(error = %e, "rejected backup upload");
            (
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": e.to_string() })),
            )
                .into_response()
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn download_backup(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    download_from(state, false, headers, id).await
}

async fn download_workout_backup(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    download_from(state, true, headers, id).await
}

async fn download_from(
    state: Arc<AppState>,
    is_workouts: bool,
    headers: HeaderMap,
    id: String,
) -> Response {
    if let Err(resp) = check_auth(&headers, &state.bearer_token) {
        return resp;
    }

    if id != "latest" {
        if let Err(e) = crate::storage::validate_snapshot_id(&id) {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({ "error": e.to_string() })),
            )
                .into_response();
        }
    }

    let state_clone = Arc::clone(&state);
    let id_clone = id.clone();
    let result = tokio::task::spawn_blocking(move || {
        let target = if is_workouts {
            &state_clone.workouts_store
        } else {
            &state_clone.store
        };
        target.load_snapshot(&id_clone)
    })
    .await;

    match result {
        Ok(Ok((meta, bytes))) => {
            let mut resp = Response::new(axum::body::Body::from(bytes));
            *resp.status_mut() = StatusCode::OK;
            let h = resp.headers_mut();
            h.insert(
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/gzip"),
            );
            if let Ok(v) = HeaderValue::from_str(&meta.sha256) {
                h.insert("x-backup-sha256", v);
            }
            if let Ok(v) = HeaderValue::from_str(&meta.db_sha256) {
                h.insert("x-backup-db-sha256", v);
            }
            if let Ok(v) = HeaderValue::from_str(&meta.id) {
                h.insert("x-backup-id", v);
            }
            resp
        }
        Ok(Err(e)) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn put_key_bundle(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    if let Err(resp) = check_auth(&headers, &state.bearer_token) {
        return resp;
    }
    match state.store.save_key_bundle(&body) {
        Ok(()) => {
            tracing::info!(bytes = body.len(), "stored encrypted ring key bundle");
            (StatusCode::OK, Json(json!({ "status": "stored" }))).into_response()
        }
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

async fn get_key_bundle(State(state): State<Arc<AppState>>, headers: HeaderMap) -> Response {
    if let Err(resp) = check_auth(&headers, &state.bearer_token) {
        return resp;
    }
    match state.store.load_key_bundle() {
        Ok(Some(bytes)) => {
            let mut resp = Response::new(axum::body::Body::from(bytes));
            *resp.status_mut() = StatusCode::OK;
            resp.headers_mut().insert(
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/json"),
            );
            resp
        }
        Ok(None) => (
            StatusCode::NOT_FOUND,
            Json(json!({ "error": "no encrypted key bundle stored" })),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "error": e.to_string() })),
        )
            .into_response(),
    }
}

/// Serve over plain HTTP (for local tests or when fronted by a local reverse proxy).
pub async fn serve_http(listener: TcpListener, router: Router) -> Result<()> {
    axum::serve(listener, router)
        .await
        .context("HTTP server failed")
}

/// Serve over HTTPS using `tokio-rustls` (default mode on FreeBSD LAN).
pub async fn serve_https(
    listener: TcpListener,
    tls_config: Arc<rustls::ServerConfig>,
    router: Router,
) -> Result<()> {
    let acceptor = TlsAcceptor::from(tls_config);
    loop {
        let (stream, peer): (tokio::net::TcpStream, SocketAddr) = match listener.accept().await {
            Ok(pair) => pair,
            Err(e) => {
                tracing::warn!(error = %e, "accept failed");
                continue;
            }
        };
        let acceptor = acceptor.clone();
        let app = router.clone();
        tokio::spawn(async move {
            let tls_stream = match acceptor.accept(stream).await {
                Ok(s) => s,
                Err(e) => {
                    tracing::debug!(%peer, error = %e, "TLS handshake failed");
                    return;
                }
            };
            let io = TokioIo::new(tls_stream);
            let service = hyper::service::service_fn(move |req: hyper::Request<Incoming>| {
                let mut app = app.clone();
                async move { app.call(req).await }
            });
            if let Err(e) = AutoBuilder::new(TokioExecutor::new())
                .serve_connection(io, service)
                .await
            {
                tracing::debug!(%peer, error = %e, "HTTPS connection ended");
            }
        });
    }
}
