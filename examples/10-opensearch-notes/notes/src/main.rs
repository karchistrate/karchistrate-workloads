//! opensearch-notes, the image of example 10-opensearch-notes.
//!
//! | Command | Runs as | Does |
//! |---|---|---|
//! | `write` | `notes-writer`, which may read and write the index | writes the notes, then stays ready |
//! | `serve` | `notes-search`, which may only read it | the MCP server with its one tool |
//!
//! | Variable | Command | Meaning |
//! |---|---|---|
//! | `OPENSEARCH_URL`, `OPENSEARCH_CA_FILE`, `OPENSEARCH_TOKEN_FILE` | both | from the platform's charts |
//! | `NOTES_INDEX` | both | the index |
//! | `NOTES_FILE` | write | the notes, a JSON list of `{id, title, text}` |
//! | `NOTES_ALLOWED_HOSTS` | serve | comma-separated `Host` values to accept (default: loopback) |
//! | `NOTES_HTTP_ADDR` | both | listen address (default `0.0.0.0:8080`) |
//! | `RUST_LOG` | both | log filter (default `info,rmcp=warn`: rmcp logs every stateless request) |

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use axum::Router;
use axum::http::StatusCode;
use axum::routing::get;
use opensearch_notes::opensearch::Index;
use opensearch_notes::server::{NotesServer, app};
use opensearch_notes::writer;
use tokio::signal::unix::{SignalKind, signal};
use tracing_subscriber::EnvFilter;

fn var(name: &str) -> Result<String> {
    std::env::var(name).with_context(|| format!("{name} is not set"))
}

fn index(name: &str) -> Result<Index> {
    Index::new(
        &var("OPENSEARCH_URL")?,
        name,
        Path::new(&var("OPENSEARCH_TOKEN_FILE")?),
        Some(Path::new(&var("OPENSEARCH_CA_FILE")?)),
    )
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .json()
        .flatten_event(true)
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info,rmcp=warn")),
        )
        .init();

    match std::env::args().nth(1).as_deref() {
        Some("write") => write().await,
        Some("serve") => {
            let hosts = std::env::var("NOTES_ALLOWED_HOSTS")
                .unwrap_or_else(|_| "localhost,127.0.0.1".into())
                .split(',')
                .map(|h| h.trim().to_owned())
                .collect();
            listen(app(NotesServer::new(index(&var("NOTES_INDEX")?)?), hosts)).await
        }
        _ => bail!("usage: opensearch-notes write|serve"),
    }
}

/// `/readyz` is 200 once every note is in the index, so Argo CD shows the unit as Healthy only then.
async fn write() -> Result<()> {
    let name = var("NOTES_INDEX")?;
    let index = index(&name)?;
    let code = writer::new_code()?;
    let notes = writer::read_notes(Path::new(&var("NOTES_FILE")?), &code)?;
    let written = Arc::new(AtomicBool::new(false));
    let ready = written.clone();
    tokio::spawn(async move {
        writer::write_all(&index, &notes, Duration::from_secs(5)).await;
        // The code is no secret. verify.sh compares the agent's answer with it.
        tracing::info!(index = name, notes = notes.len(), code, "notes written");
        written.store(true, Ordering::Release);
    });
    listen(
        Router::new()
            .route("/healthz", get(|| async { "ok" }))
            .route(
                "/readyz",
                get(move || async move {
                    if ready.load(Ordering::Acquire) {
                        (StatusCode::OK, "written")
                    } else {
                        (StatusCode::SERVICE_UNAVAILABLE, "not written yet")
                    }
                }),
            ),
    )
    .await
}

async fn listen(app: Router) -> Result<()> {
    let addr = std::env::var("NOTES_HTTP_ADDR").unwrap_or_else(|_| "0.0.0.0:8080".into());
    let listener = tokio::net::TcpListener::bind(&addr)
        .await
        .with_context(|| format!("listen on {addr}"))?;
    let mut sigterm = signal(SignalKind::terminate())?;
    tracing::info!(addr, "listening");
    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            sigterm.recv().await;
        })
        .await?;
    Ok(())
}
