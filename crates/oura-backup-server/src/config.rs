use std::fs;
use std::io::BufReader;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{anyhow, Context, Result};
use rcgen::{CertificateParams, DnType, KeyPair, SanType};
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum VaultTlsMode {
    SelfSigned,
    ExternalCa,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct VaultMeta {
    pub tls_mode: VaultTlsMode,
    pub pin_cert: bool,
    pub tls_cert: Option<PathBuf>,
}

#[derive(Clone, Debug)]
pub struct InitResult {
    pub cert_path: PathBuf,
    pub key_path: PathBuf,
    pub token_path: PathBuf,
    pub token: String,
    pub cert_sha256: Option<String>,
    pub pairing_uri: String,
}

pub fn config_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("config")
}

pub fn cert_path(data_dir: &Path) -> PathBuf {
    config_dir(data_dir).join("cert.pem")
}

pub fn key_path(data_dir: &Path) -> PathBuf {
    config_dir(data_dir).join("key.pem")
}

pub fn token_path(data_dir: &Path) -> PathBuf {
    config_dir(data_dir).join("token")
}

pub fn vault_meta_path(data_dir: &Path) -> PathBuf {
    config_dir(data_dir).join("vault.json")
}

pub fn load_vault_meta(data_dir: &Path) -> Option<VaultMeta> {
    let raw = fs::read(vault_meta_path(data_dir)).ok()?;
    serde_json::from_slice(&raw).ok()
}

fn save_vault_meta(data_dir: &Path, meta: &VaultMeta) -> Result<()> {
    let path = vault_meta_path(data_dir);
    let bytes = serde_json::to_vec_pretty(meta)?;
    fs::write(&path, bytes).with_context(|| format!("writing {}", path.display()))?;
    set_file_mode(&path, 0o600);
    Ok(())
}

/// Resolve the TLS pin to include in `print-pairing` without ever returning a stale
/// self-signed pin after switching a vault to an external local-CA certificate.
pub fn resolve_pairing_pin(
    data_dir: &Path,
    cli_tls_cert: Option<&Path>,
    force_pin: bool,
    no_pin: bool,
) -> Result<Option<String>> {
    if no_pin {
        return Ok(None);
    }

    let meta = load_vault_meta(data_dir);

    if force_pin {
        let cert = cli_tls_cert
            .map(PathBuf::from)
            .or_else(|| meta.and_then(|m| m.tls_cert))
            .unwrap_or_else(|| cert_path(data_dir));
        return Ok(Some(load_cert_sha256(&cert)?));
    }

    // Passing `--tls-cert` explicitly means an external CA cert -> omit pin unless `--pin-cert`.
    if cli_tls_cert.is_some() {
        return Ok(None);
    }

    if let Some(meta) = meta {
        if !meta.pin_cert || meta.tls_mode == VaultTlsMode::ExternalCa {
            return Ok(None);
        }
        let cert = meta.tls_cert.unwrap_or_else(|| cert_path(data_dir));
        return Ok(Some(load_cert_sha256(&cert)?));
    }

    let default_cert = cert_path(data_dir);
    if default_cert.exists() {
        Ok(Some(load_cert_sha256(&default_cert)?))
    } else {
        Ok(None)
    }
}

/// Initialize the vault using a user-supplied TLS certificate (e.g. issued by a local
/// CA already trusted by your devices) and private key. Validates the cert/key pair
/// without copying or modifying them, generates a bearer token, and produces a
/// pin-free pairing URI by default so cert rotation works transparently.
pub fn init_with_existing_cert(
    data_dir: &Path,
    host: &str,
    port: u16,
    existing_cert: &Path,
    existing_key: &Path,
    include_pin: bool,
    force: bool,
) -> Result<InitResult> {
    let cfg = config_dir(data_dir);
    let snaps = data_dir.join("snapshots");
    fs::create_dir_all(&cfg).with_context(|| format!("creating {}", cfg.display()))?;
    fs::create_dir_all(&snaps).with_context(|| format!("creating {}", snaps.display()))?;
    set_dir_mode(&cfg, 0o700);
    set_dir_mode(&snaps, 0o700);

    // Validate the provided certificate chain and private key immediately.
    let _ = load_tls_config(existing_cert, existing_key)
        .context("validating provided TLS certificate and private key")?;
    let cert_sha256 = if include_pin {
        Some(load_cert_sha256(existing_cert)?)
    } else {
        None
    };

    let tok_file = token_path(data_dir);
    let token = if tok_file.exists() && !force {
        load_token(&tok_file)?
    } else {
        generate_and_write_token(&tok_file)?
    };

    save_vault_meta(
        data_dir,
        &VaultMeta {
            tls_mode: VaultTlsMode::ExternalCa,
            pin_cert: include_pin,
            tls_cert: Some(existing_cert.to_path_buf()),
        },
    )?;

    let pairing_uri = build_pairing_uri(host, port, &token, cert_sha256.as_deref());

    Ok(InitResult {
        cert_path: existing_cert.to_path_buf(),
        key_path: existing_key.to_path_buf(),
        token_path: tok_file,
        token,
        cert_sha256,
        pairing_uri,
    })
}

/// Initialize a self-signed TLS certificate, private key, and bearer token inside `data_dir/config/`.
/// Refuses to overwrite existing credentials unless `force` is true.
pub fn init_server(
    data_dir: &Path,
    host: &str,
    port: u16,
    extra_sans: &[String],
    force: bool,
) -> Result<InitResult> {
    let cfg = config_dir(data_dir);
    let snaps = data_dir.join("snapshots");
    fs::create_dir_all(&cfg).with_context(|| format!("creating {}", cfg.display()))?;
    fs::create_dir_all(&snaps).with_context(|| format!("creating {}", snaps.display()))?;
    set_dir_mode(&cfg, 0o700);
    set_dir_mode(&snaps, 0o700);

    let cert_file = cert_path(data_dir);
    let key_file = key_path(data_dir);
    let tok_file = token_path(data_dir);

    if !force && (cert_file.exists() || key_file.exists() || tok_file.exists()) {
        return Err(anyhow!(
            "credentials already exist under {}; pass --force to regenerate",
            cfg.display()
        ));
    }

    let mut params = CertificateParams::default();
    params
        .distinguished_name
        .push(DnType::CommonName, format!("Open Oura Backup ({host})"));
    params.is_ca = rcgen::IsCa::NoCa;

    let mut all_sans: Vec<String> = vec![host.to_string(), "localhost".to_string(), "127.0.0.1".to_string()];
    for s in extra_sans {
        let trimmed = s.trim();
        if !trimmed.is_empty() && !all_sans.contains(&trimmed.to_string()) {
            all_sans.push(trimmed.to_string());
        }
    }

    for san in &all_sans {
        if let Ok(ip) = san.parse::<IpAddr>() {
            params.subject_alt_names.push(SanType::IpAddress(ip));
        } else {
            params
                .subject_alt_names
                .push(SanType::DnsName(san.clone().try_into().with_context(|| {
                    format!("invalid DNS SAN {san:?}")
                })?));
        }
    }

    // Valid for 10 years (LAN self-signed cert pinned by SHA-256 fingerprint in the iOS app).
    let now = rcgen::date_time_ymd(2025, 1, 1);
    let later = rcgen::date_time_ymd(2036, 12, 31);
    params.not_before = now;
    params.not_after = later;

    let key_pair = KeyPair::generate().context("generating ECDSA key pair")?;
    let cert = params
        .self_signed(&key_pair)
        .context("signing self-signed TLS certificate")?;

    let cert_der = cert.der();
    let cert_sha256 = hex::encode(Sha256::digest(cert_der.as_ref()));

    fs::write(&cert_file, cert.pem()).with_context(|| format!("writing {}", cert_file.display()))?;
    fs::write(&key_file, key_pair.serialize_pem())
        .with_context(|| format!("writing {}", key_file.display()))?;
    set_file_mode(&cert_file, 0o644);
    set_file_mode(&key_file, 0o600);

    let token = generate_and_write_token(&tok_file)?;
    save_vault_meta(
        data_dir,
        &VaultMeta {
            tls_mode: VaultTlsMode::SelfSigned,
            pin_cert: true,
            tls_cert: Some(cert_file.clone()),
        },
    )?;

    let pairing_uri = build_pairing_uri(host, port, &token, Some(&cert_sha256));

    Ok(InitResult {
        cert_path: cert_file,
        key_path: key_file,
        token_path: tok_file,
        token,
        cert_sha256: Some(cert_sha256),
        pairing_uri,
    })
}

fn generate_and_write_token(tok_file: &Path) -> Result<String> {
    let mut raw_token = [0u8; 32];
    getrandom::getrandom(&mut raw_token).map_err(|e| anyhow!("CSPRNG failed: {e}"))?;
    let token = hex::encode(raw_token);
    fs::write(tok_file, format!("{token}\n"))
        .with_context(|| format!("writing {}", tok_file.display()))?;
    set_file_mode(tok_file, 0o600);
    Ok(token)
}

pub fn build_pairing_uri(host: &str, port: u16, token: &str, cert_sha256: Option<&str>) -> String {
    let base_url = if host.contains(':') && !host.starts_with('[') {
        format!("https://[{host}]:{port}")
    } else {
        format!("https://{host}:{port}")
    };
    let encoded_url = percent_encode(&base_url);
    match cert_sha256.filter(|s| !s.is_empty()) {
        Some(pin) => format!("ourabackup://v1?url={encoded_url}&token={token}&pin={pin}"),
        None => format!("ourabackup://v1?url={encoded_url}&token={token}"),
    }
}

fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for b in input.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

pub fn load_token(path: &Path) -> Result<String> {
    let raw = fs::read_to_string(path)
        .with_context(|| format!("reading bearer token from {}", path.display()))?;
    let token = raw.trim().to_string();
    if token.len() < 32 {
        return Err(anyhow!(
            "bearer token in {} is too short (expected >= 32 chars)",
            path.display()
        ));
    }
    Ok(token)
}

pub fn load_cert_sha256(cert_file: &Path) -> Result<String> {
    let certs = load_certs(cert_file)?;
    let leaf = certs
        .first()
        .ok_or_else(|| anyhow!("no certificates found in {}", cert_file.display()))?;
    Ok(hex::encode(Sha256::digest(leaf.as_ref())))
}

pub fn load_tls_config(cert_file: &Path, key_file: &Path) -> Result<Arc<ServerConfig>> {
    let certs = load_certs(cert_file)?;
    let key = load_private_key(key_file)?;
    let provider = rustls::crypto::ring::default_provider();
    let cfg = ServerConfig::builder_with_provider(Arc::new(provider))
        .with_safe_default_protocol_versions()
        .context("configuring TLS protocol versions")?
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .context("loading TLS certificate and private key")?;
    Ok(Arc::new(cfg))
}

fn load_certs(path: &Path) -> Result<Vec<CertificateDer<'static>>> {
    let f = fs::File::open(path).with_context(|| format!("opening {}", path.display()))?;
    let mut reader = BufReader::new(f);
    let certs: Vec<CertificateDer<'static>> = rustls_pemfile::certs(&mut reader)
        .collect::<std::result::Result<_, _>>()
        .with_context(|| format!("parsing PEM certs in {}", path.display()))?;
    if certs.is_empty() {
        return Err(anyhow!("no PEM certificates found in {}", path.display()));
    }
    Ok(certs)
}

fn load_private_key(path: &Path) -> Result<PrivateKeyDer<'static>> {
    let f = fs::File::open(path).with_context(|| format!("opening {}", path.display()))?;
    let mut reader = BufReader::new(f);
    rustls_pemfile::private_key(&mut reader)
        .with_context(|| format!("parsing PEM private key in {}", path.display()))?
        .ok_or_else(|| anyhow!("no private key found in {}", path.display()))
}

#[cfg(unix)]
fn set_file_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(mode));
}

#[cfg(not(unix))]
fn set_file_mode(_path: &Path, _mode: u32) {}

#[cfg(unix)]
fn set_dir_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(mode));
}

#[cfg(not(unix))]
fn set_dir_mode(_path: &Path, _mode: u32) {}
