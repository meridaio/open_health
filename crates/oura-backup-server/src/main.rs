use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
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
    /// Generate a self-signed TLS certificate, bearer token, and iOS pairing URI.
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
        /// Additional DNS names or IPs to include in the certificate SANs (repeatable).
        #[arg(long = "san")]
        sans: Vec<String>,
        /// Overwrite existing certificate and bearer token.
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

    /// Print the iOS pairing URI and pinned certificate SHA-256 for an existing vault.
    PrintPairing {
        #[arg(long, env = "OURA_BACKUP_DATA_DIR", default_value = "./oura-backup-data")]
        data_dir: PathBuf,
        #[arg(long, default_value = "oura-backup.home.arpa")]
        host: String,
        #[arg(long, default_value_t = 8443)]
        port: u16,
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
            sans,
            force,
        } => {
            let res = config::init_server(&data_dir, &host, port, &sans, force)?;
            println!("Initialized Open Oura backup vault in {}", data_dir.display());
            println!("  TLS cert : {}", res.cert_path.display());
            println!("  TLS key  : {}", res.key_path.display());
            println!("  Token    : {}", res.token_path.display());
            println!("  TLS pin  : {}", res.cert_sha256);
            println!();
            println!("Paste this pairing URI into Open Oura -> Your ring -> Home server backup:");
            println!("  {}", res.pairing_uri);
        }

        Command::PrintPairing {
            data_dir,
            host,
            port,
        } => {
            let token = config::load_token(&config::token_path(&data_dir))?;
            let pin = config::load_cert_sha256(&config::cert_path(&data_dir))?;
            let uri = config::build_pairing_uri(&host, port, &token, &pin);
            println!("TLS pin : {pin}");
            println!("URI     : {uri}");
        }

        Command::Inspect { file } => {
            let report = inspect_gzip_backup(&file)?;
            println!("{}", serde_json::to_string_pretty(&report)?);
        }

        Command::Serve {
            data_dir,
            bind,
            retain,
            max_upload_mb,
            plain_http,
        } => {
            let store = BackupStore::new(data_dir.clone(), retain)?;
            let token = config::load_token(&config::token_path(&data_dir))?;
            let cert_file = config::cert_path(&data_dir);
            let key_file = config::key_path(&data_dir);
            let cert_sha256 = if plain_http {
                None
            } else {
                Some(config::load_cert_sha256(&cert_file)?)
            };

            let state = Arc::new(AppState {
                store,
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
                    tls_pin = cert_sha256.as_deref().unwrap_or(""),
                    "listening (HTTPS)"
                );
                serve_https(listener, tls_cfg, router).await?;
            }
        }
    }
    Ok(())
}
