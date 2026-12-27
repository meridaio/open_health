use std::future::Future;
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::task::{Context as TaskContext, Poll};
use std::time::Duration;

use anyhow::Result;
use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Extension, Path, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::middleware::{self, Next};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use hyper::body::Incoming;
use hyper::server::conn::http1;
use hyper_util::rt::TokioIo;
use serde_json::json;
use subtle::ConstantTimeEq;
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio::net::TcpListener;
use tokio::sync::Semaphore;
use tokio::time::{Instant, Sleep};
use tokio_rustls::TlsAcceptor;
use tower::Service;

use crate::storage::{BackupStore, UploadHeaders};

/// Default limits for LAN deployment (preventing OOM / fd exhaustion on FreeBSD jails).
pub const DEFAULT_MAX_CONNECTIONS: usize = 64;
pub const DEFAULT_MAX_CONCURRENT_UPLOADS: usize = 2;
pub const DEFAULT_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
pub const DEFAULT_HEADER_READ_TIMEOUT: Duration = Duration::from_secs(15);
pub const DEFAULT_IDLE_TIMEOUT: Duration = Duration::from_secs(30);

/// Tracks whether a connection is currently executing server-side handler work (after
/// the HTTP request body has been fully received) so `IdleTimeoutStream` never cuts
/// off a client waiting for a slow `PRAGMA quick_check` or disk fsync.
#[derive(Clone, Default)]
pub struct ConnectionActivity {
    processing: Arc<AtomicUsize>,
    needs_reset: Arc<std::sync::atomic::AtomicBool>,
}

impl ConnectionActivity {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn enter_processing(&self) -> ProcessingGuard {
        self.processing.fetch_add(1, Ordering::AcqRel);
        ProcessingGuard {
            processing: Arc::clone(&self.processing),
            needs_reset: Arc::clone(&self.needs_reset),
        }
    }

    pub fn is_processing(&self) -> bool {
        self.processing.load(Ordering::Acquire) > 0
    }

    pub fn take_needs_reset(&self) -> bool {
        self.needs_reset.swap(false, Ordering::AcqRel)
    }
}

pub struct ProcessingGuard {
    processing: Arc<AtomicUsize>,
    needs_reset: Arc<std::sync::atomic::AtomicBool>,
}

impl Drop for ProcessingGuard {
    fn drop(&mut self) {
        self.needs_reset.store(true, Ordering::Release);
        self.processing.fetch_sub(1, Ordering::AcqRel);
    }
}

pub struct AppState {
    pub store: BackupStore,
    pub workouts_store: BackupStore,
    pub bearer_token: String,
    pub cert_sha256: Option<String>,
    pub upload_slots: Arc<Semaphore>,
}

impl AppState {
    pub fn new(
        store: BackupStore,
        workouts_store: BackupStore,
        bearer_token: String,
        cert_sha256: Option<String>,
    ) -> Self {
        Self {
            store,
            workouts_store,
            bearer_token,
            cert_sha256,
            upload_slots: Arc::new(Semaphore::new(DEFAULT_MAX_CONCURRENT_UPLOADS)),
        }
    }
}

pub fn build_router(state: Arc<AppState>, max_upload_bytes: usize) -> Router {
    let protected = Router::new()
        .route("/v1/backups", get(list_backups).post(upload_backup))
        .route("/v1/backups/:id", get(download_backup))
        .route(
            "/v1/workouts/backups",
            get(list_workout_backups).post(upload_workout_backup),
        )
        .route("/v1/workouts/backups/:id", get(download_workout_backup))
        .route("/v1/key-bundle", get(get_key_bundle).put(put_key_bundle))
        // Body limit applies inside the auth+slot middleware so unauthenticated requests
        // are rejected with 401 BEFORE any body bytes are read or buffered in memory.
        .layer(DefaultBodyLimit::max(max_upload_bytes))
        .layer(middleware::from_fn_with_state(
            state.clone(),
            require_bearer_and_upload_slot,
        ));

    Router::new()
        .route("/v1/health", get(health))
        .merge(protected)
        .with_state(state)
}

/// Runs BEFORE body extraction: validates Bearer token in constant time and caps
/// concurrent POST/PUT upload buffering so unauthenticated or burst uploads cannot OOM.
async fn require_bearer_and_upload_slot(
    State(state): State<Arc<AppState>>,
    req: Request,
    next: Next,
) -> Response {
    if let Err(resp) = check_auth(req.headers(), &state.bearer_token) {
        return resp;
    }

    let is_write = matches!(
        *req.method(),
        axum::http::Method::POST | axum::http::Method::PUT
    );
    let _permit = if is_write {
        match state.upload_slots.clone().try_acquire_owned() {
            Ok(p) => Some(p),
            Err(_) => {
                return (
                    StatusCode::TOO_MANY_REQUESTS,
                    Json(json!({ "error": "too many concurrent uploads" })),
                )
                    .into_response();
            }
        }
    } else {
        None
    };

    next.run(req).await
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

async fn list_backups(
    State(state): State<Arc<AppState>>,
    activity: Option<Extension<ConnectionActivity>>,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    list_from(&state.store)
}

async fn list_workout_backups(
    State(state): State<Arc<AppState>>,
    activity: Option<Extension<ConnectionActivity>>,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    list_from(&state.workouts_store)
}

fn list_from(store: &BackupStore) -> Response {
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
    activity: Option<Extension<ConnectionActivity>>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    upload_to(state, false, headers, body).await
}

async fn upload_workout_backup(
    State(state): State<Arc<AppState>>,
    activity: Option<Extension<ConnectionActivity>>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    upload_to(state, true, headers, body).await
}

async fn upload_to(
    state: Arc<AppState>,
    is_workouts: bool,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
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
    activity: Option<Extension<ConnectionActivity>>,
    Path(id): Path<String>,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    download_from(state, false, id).await
}

async fn download_workout_backup(
    State(state): State<Arc<AppState>>,
    activity: Option<Extension<ConnectionActivity>>,
    Path(id): Path<String>,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
    download_from(state, true, id).await
}

async fn download_from(state: Arc<AppState>, is_workouts: bool, id: String) -> Response {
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
    activity: Option<Extension<ConnectionActivity>>,
    body: Bytes,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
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

async fn get_key_bundle(
    State(state): State<Arc<AppState>>,
    activity: Option<Extension<ConnectionActivity>>,
) -> Response {
    let _busy = activity.map(|Extension(a)| a.enter_processing());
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

/// Async stream wrapper that closes a connection with `TimedOut` after `timeout`
/// of read/write inactivity, while suspending the idle timer during server-side
/// request processing (`ConnectionActivity::is_processing()`).
pub struct IdleTimeoutStream<S> {
    inner: S,
    timeout: Duration,
    sleep: Pin<Box<Sleep>>,
    activity: ConnectionActivity,
}

impl<S> IdleTimeoutStream<S> {
    pub fn new(inner: S, timeout: Duration, activity: ConnectionActivity) -> Self {
        Self {
            inner,
            timeout,
            sleep: Box::pin(tokio::time::sleep(timeout)),
            activity,
        }
    }

    fn reset(&mut self) {
        self.sleep.as_mut().reset(Instant::now() + self.timeout);
    }
}

impl<S: AsyncRead + Unpin> AsyncRead for IdleTimeoutStream<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        match Pin::new(&mut self.inner).poll_read(cx, buf) {
            Poll::Ready(Ok(())) => {
                if buf.filled().len() > before {
                    self.reset();
                }
                Poll::Ready(Ok(()))
            }
            Poll::Ready(Err(e)) => Poll::Ready(Err(e)),
            Poll::Pending => {
                // Never kill the connection while a handler is actively processing
                // an already-received request (e.g. decompress + PRAGMA quick_check).
                if self.activity.is_processing() {
                    self.reset();
                    return Poll::Pending;
                }
                if self.activity.take_needs_reset() {
                    self.reset();
                }
                if self.sleep.as_mut().poll(cx).is_ready() {
                    Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "connection idle timeout",
                    )))
                } else {
                    Poll::Pending
                }
            }
        }
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for IdleTimeoutStream<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match Pin::new(&mut self.inner).poll_write(cx, buf) {
            Poll::Ready(Ok(n)) => {
                if n > 0 {
                    let _ = self.activity.take_needs_reset();
                    self.reset();
                }
                Poll::Ready(Ok(n))
            }
            Poll::Ready(Err(e)) => Poll::Ready(Err(e)),
            Poll::Pending => {
                if self.activity.is_processing() {
                    self.reset();
                    return Poll::Pending;
                }
                if self.activity.take_needs_reset() {
                    self.reset();
                }
                if self.sleep.as_mut().poll(cx).is_ready() {
                    Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "connection write idle timeout",
                    )))
                } else {
                    Poll::Pending
                }
            }
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

#[derive(Clone, Copy, Debug)]
pub struct ServeLimits {
    pub max_connections: usize,
    pub handshake_timeout: Duration,
    pub header_read_timeout: Duration,
    pub idle_timeout: Duration,
}

impl Default for ServeLimits {
    fn default() -> Self {
        Self {
            max_connections: DEFAULT_MAX_CONNECTIONS,
            handshake_timeout: DEFAULT_HANDSHAKE_TIMEOUT,
            header_read_timeout: DEFAULT_HEADER_READ_TIMEOUT,
            idle_timeout: DEFAULT_IDLE_TIMEOUT,
        }
    }
}

async fn serve_http1_stream<S>(stream: S, peer: SocketAddr, router: Router, limits: ServeLimits)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let activity = ConnectionActivity::new();
    let io = TokioIo::new(IdleTimeoutStream::new(
        stream,
        limits.idle_timeout,
        activity.clone(),
    ));
    let service = hyper::service::service_fn(move |mut req: hyper::Request<Incoming>| {
        let mut app = router.clone();
        req.extensions_mut().insert(activity.clone());
        async move { app.call(req).await }
    });
    let mut builder = http1::Builder::new();
    builder
        .timer(hyper_util::rt::TokioTimer::new())
        .header_read_timeout(limits.header_read_timeout)
        .keep_alive(true);
    if let Err(e) = builder.serve_connection(io, service).await {
        tracing::debug!(%peer, error = %e, "connection ended");
    }
}

/// Serve over plain HTTP with bounded concurrency and idle/header timeouts.
pub async fn serve_http(listener: TcpListener, router: Router) -> Result<()> {
    serve_http_with_limits(listener, router, ServeLimits::default()).await
}

pub async fn serve_http_with_limits(
    listener: TcpListener,
    router: Router,
    limits: ServeLimits,
) -> Result<()> {
    let conn_slots = Arc::new(Semaphore::new(limits.max_connections.max(1)));
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(e) => {
                tracing::warn!(error = %e, "accept failed");
                continue;
            }
        };
        let Ok(permit) = conn_slots.clone().try_acquire_owned() else {
            tracing::warn!(%peer, "max connections reached; dropping connection");
            drop(stream);
            continue;
        };
        let app = router.clone();
        tokio::spawn(async move {
            let _permit = permit;
            serve_http1_stream(stream, peer, app, limits).await;
        });
    }
}

/// Serve over HTTPS using `tokio-rustls` with bounded concurrency, handshake timeout,
/// header read timeout, and per-connection idle timeout.
pub async fn serve_https(
    listener: TcpListener,
    tls_config: Arc<rustls::ServerConfig>,
    router: Router,
) -> Result<()> {
    serve_https_with_limits(listener, tls_config, router, ServeLimits::default()).await
}

pub async fn serve_https_with_limits(
    listener: TcpListener,
    tls_config: Arc<rustls::ServerConfig>,
    router: Router,
    limits: ServeLimits,
) -> Result<()> {
    let acceptor = TlsAcceptor::from(tls_config);
    let conn_slots = Arc::new(Semaphore::new(limits.max_connections.max(1)));
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(pair) => pair,
            Err(e) => {
                tracing::warn!(error = %e, "accept failed");
                continue;
            }
        };
        let Ok(permit) = conn_slots.clone().try_acquire_owned() else {
            tracing::warn!(%peer, "max connections reached; dropping TLS connection");
            drop(stream);
            continue;
        };
        let acceptor = acceptor.clone();
        let app = router.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let tls_stream = match tokio::time::timeout(
                limits.handshake_timeout,
                acceptor.accept(stream),
            )
            .await
            {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => {
                    tracing::debug!(%peer, error = %e, "TLS handshake failed");
                    return;
                }
                Err(_) => {
                    tracing::debug!(%peer, "TLS handshake timed out");
                    return;
                }
            };
            serve_http1_stream(tls_stream, peer, app, limits).await;
        });
    }
}
