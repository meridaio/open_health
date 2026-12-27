use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use clap::{Parser, Subcommand};
use tokio::net::TcpListener;
use tracing_subscriber::EnvFilter;

use oura_backup_server::config;
use oura_backup_server::server::{build_router, serve_http, serve_https, AppState};
use oura_backup_server::storage::{inspect_gzip_backup, BackupStore};

#[derive(Parser)]
#[command(
    name = "oura-backup-server",
    version,
    about = "Zero-cloud LAN HTTPS backup & restore server for Open Oura (FreeBSD/Linux/macOS)"
)]
struct Cli {
    #[command(subcommand)]
    cmd: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Initialize a vault: generate bearer token and either use your own CA-signed
    /// TLS certificate (`--tls-cert` + `--tls-key`) or generate a self-signed cert.
    Init {
        /// Vault directory (e.g. /var/db/oura-backup on a ZFS dataset).
        #[arg(long, env = "OURA_BACKUP_DATA_DIR", default_value = "./oura-backup-data")]
        data_dir: PathBuf,
        /// LAN hostname or IP the iPhone will connect to (e.g. oura-backup.home.arpa or 192.168.1.50).
        #[arg(long, default_value = "oura-backup.home.arpa")]
        host: String,
        /// HTTPS port the server will listen on.
        #[arg(long, default_value_t = 8443)]
        port: u16,
        /// Path to an existing PEM certificate (or fullchain) signed by your own local CA.
        /// When provided (with --tls-key), no self-signed cert is generated and the pairing
        /// URI omits `pin` by default so iOS trusts your installed CA across cert renewals.
        #[arg(long, env = "OURA_BACKUP_TLS_CERT")]
        tls_cert: Option<PathBuf>,
        /// Path to the PEM private key matching --tls-cert.
        #[arg(long, env = "OURA_BACKUP_TLS_KEY")]
        tls_key: Option<PathBuf>,
        /// Include a leaf certificate SHA-256 pin in the pairing URI even when using --tls-cert.
        #[arg(long)]
        pin_cert: bool,
        /// Additional DNS names or IPs for self-signed cert SANs (ignored with --tls-cert).
        #[arg(long = "san")]
        sans: Vec<String>,
        /// Overwrite existing self-signed certificate and/or regenerate bearer token.
        #[arg(long)]
        force: bool,
    },

    /// Start the backup & restore daemon.
    Serve {
        /// Vault directory created by `init`.
        #[arg(long, env = "OURA_BACKUP_DATA_DIR", default_value = "./oura-backup-data")]
        data_dir: PathBuf,
        /// Address and port to bind (e.g. 0.0.0.0:8443 or 192.168.1.50:8443).
        #[arg(long, env = "OURA_BACKUP_BIND", default_value = "0.0.0.0:8443")]
        bind: SocketAddr,
        /// Custom PEM certificate (or fullchain) path. Defaults to `<data-dir>/config/cert.pem`.
        #[arg(long, env = "OURA_BACKUP_TLS_CERT")]
        tls_cert: Option<PathBuf>,
        /// Custom PEM private key path. Defaults to `<data-dir>/config/key.pem`.
        #[arg(long, env = "OURA_BACKUP_TLS_KEY")]
        tls_key: Option<PathBuf>,
        /// Custom bearer token file path. Defaults to `<data-dir>/config/token`.
        #[arg(long, env = "OURA_BACKUP_TOKEN_FILE")]
        token_file: Option<PathBuf>,
        /// Number of recent compressed snapshots to retain on disk (ZFS snapshots keep older history).
        #[arg(long, env = "OURA_BACKUP_RETAIN", default_value_t = 90)]
        retain: usize,
        /// Maximum compressed upload size in MiB.
        #[arg(long, env = "OURA_BACKUP_MAX_UPLOAD_MB", default_value_t = 256)]
        max_upload_mb: usize,
        /// Serve plain HTTP instead of HTTPS (only if behind a local TLS reverse proxy).
        #[arg(long)]
        plain_http: bool,
    },

    /// Print the iOS pairing URI for an existing vault.
    PrintPairing {
        #[arg(long, env = "OURA_BACKUP_DATA_DIR", default_value = "./oura-backup-data")]
        data_dir: PathBuf,
        #[arg(long, default_value = "oura-backup.home.arpa")]
        host: String,
        #[arg(long, default_value_t = 8443)]
        port: u16,
        /// Custom PEM certificate path (used only if `--pin-cert` is passed).
        #[arg(long, env = "OURA_BACKUP_TLS_CERT")]
        tls_cert: Option<PathBuf>,
        /// Omit the TLS certificate pin (recommended when using a device-trusted local CA).
        #[arg(long)]
        no_pin: bool,
    },

    /// Decompress and verify a stored `.sqlite.gz` snapshot.
    Inspect {
        /// Path to the `.sqlite.gz` snapshot file.
        file: PathBuf,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .init();

    let cli = Cli::parse();
    match cli.cmd {
        Command::Init {
            data_dir,
            host,
            port,
            tls_cert,
            tls_key,
            pin_cert,
            sans,
            force,
        } => {
            let res = match (tls_cert, tls_key) {
                (Some(cert), Some(key)) => config::init_with_existing_cert(
                    &data_dir, &host, port, &cert, &key, pin_cert, force,
                )?,
                (None, None) => config::init_server(&data_dir, &host, port, &sans, force)?,
                _ => {
                    return Err(anyhow!(
                        "both --tls-cert and --tls-key must be provided together"
                    ));
                }
            };
            println!("Initialized Open Oura backup vault in {}", data_dir.display());
            println!("  TLS cert : {}", res.cert_path.display());
            println!("  TLS key  : {}", res.key_path.display());
            println!("  Token    : {}", res.token_path.display());
            match &res.cert_sha256 {
                Some(pin) => println!("  TLS pin  : {pin}"),
                None => println!("  TLS pin  : (none — using device-trusted local CA)"),
            }
            println!();
            println!("Paste this pairing URI into Open Oura -> Your ring -> Home server backup:");
            println!("  {}", res.pairing_uri);
        }

        Command::PrintPairing {
            data_dir,
            host,
            port,
            tls_cert,
            no_pin,
        } => {
            let token = config::load_token(&config::token_path(&data_dir))?;
            let cert_file = tls_cert.unwrap_or_else(|| config::cert_path(&data_dir));
            let pin = if no_pin || !cert_file.exists() {
                None
            } else {
                Some(config::load_cert_sha256(&cert_file)?)
            };
            let uri = config::build_pairing_uri(&host, port, &token, pin.as_deref());
            match &pin {
                Some(p) => println!("TLS pin : {p}"),
                None => println!("TLS pin : (none — using device-trusted local CA)"),
            }
            println!("URI     : {uri}");
        }

        Command::Inspect { file } => {
            let report = inspect_gzip_backup(&file)?;
            println!("{}", serde_json::to_string_pretty(&report)?);
        }

        Command::Serve {
            data_dir,
            bind,
            tls_cert,
            tls_key,
            token_file,
            retain,
            max_upload_mb,
            plain_http,
        } => {
            if tls_cert.is_some() != tls_key.is_some() {
                return Err(anyhow!(
                    "both --tls-cert and --tls-key must be provided together"
                ));
            }
            let store = BackupStore::new(data_dir.clone(), retain)?;
            let workouts_store = BackupStore::new_in_subdir(data_dir.clone(), "workouts", retain)?;
            let tok_path = token_file.unwrap_or_else(|| config::token_path(&data_dir));
            let token = config::load_token(&tok_path)?;
            let cert_file = tls_cert.unwrap_or_else(|| config::cert_path(&data_dir));
            let key_file = tls_key.unwrap_or_else(|| config::key_path(&data_dir));
            let cert_sha256 = if plain_http {
                None
            } else {
                Some(config::load_cert_sha256(&cert_file)?)
            };

            let state = Arc::new(AppState {
                store,
                workouts_store,
                bearer_token: token,
                cert_sha256: cert_sha256.clone(),
            });
            let router = build_router(state, max_upload_mb * 1024 * 1024);
            let listener = TcpListener::bind(bind)
                .await
                .with_context(|| format!("binding to {bind}"))?;

            if plain_http {
                tracing::info!(%bind, data_dir = %data_dir.display(), "listening (plain HTTP)");
                serve_http(listener, router).await?;
            } else {
                let tls_cfg = config::load_tls_config(&cert_file, &key_file)?;
                tracing::info!(
                    %bind,
                    data_dir = %data_dir.display(),
                    tls_cert = %cert_file.display(),
                    tls_pin = cert_sha256.as_deref().unwrap_or(""),
                    "listening (HTTPS)"
                );
                serve_https(listener, tls_cfg, router).await?;
            }
        }
    }
    Ok(())
}
