//! One tool over MCP (stateless Streamable HTTP): `search_notes`.
//!
//! The server neither authenticates nor authorizes its callers. agentgateway does both and passes on
//! only the verified caller, in [`CALLER_HEADER`]; the NetworkPolicy makes the gateway the only
//! client, so the header can be trusted. To OpenSearch the server is its own ServiceAccount, which
//! may only read, so a mistake in here can't change a note.

use std::sync::Arc;

use axum::Router;
use axum::http::{header::AUTHORIZATION, request::Parts};
use axum::routing::get;
use rmcp::handler::server::router::tool::ToolRouter;
use rmcp::handler::server::tool::Extension;
use rmcp::handler::server::wrapper::Parameters;
use rmcp::model::{Implementation, ServerCapabilities, ServerConfig};
use rmcp::transport::streamable_http_server::session::never::NeverSessionManager;
use rmcp::transport::streamable_http_server::{StreamableHttpServerConfig, StreamableHttpService};
use rmcp::{ErrorData, ServerHandler, schemars, tool, tool_handler, tool_router};

use crate::opensearch::{Index, Note};

/// The verified `sub` of the caller's token, set by agentgateway.
pub const CALLER_HEADER: &str = "x-caller-sub";
pub const MAX_QUERY_CHARS: usize = 200;

#[derive(Clone)]
pub struct NotesServer {
    index: Index,
    tool_router: ToolRouter<Self>,
}

#[derive(serde::Deserialize, schemars::JsonSchema)]
pub struct Search {
    #[schemars(description = "Words to look for, at most 200 characters")]
    pub query: String,
}

/// One block for each note. The first line is how the agent names its source.
fn show(notes: &[Note]) -> String {
    if notes.is_empty() {
        return "No note has any of these words.".into();
    }
    notes
        .iter()
        .map(|note| format!("[{}] {}\n{}\n", note.id, note.title, note.text))
        .collect::<Vec<_>>()
        .join("\n")
}

#[tool_router]
impl NotesServer {
    pub fn new(index: Index) -> Self {
        Self {
            index,
            tool_router: Self::tool_router(),
        }
    }

    #[tool(
        description = "Search the notes by words. Returns the best matches, each as [id] title and then its text.",
        annotations(read_only_hint = true)
    )]
    async fn search_notes(
        &self,
        Extension(parts): Extension<Parts>,
        Parameters(Search { query }): Parameters<Search>,
    ) -> Result<String, ErrorData> {
        let caller = parts
            .headers
            .get(CALLER_HEADER)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("unknown");
        // It must not: the gateway keeps it.
        let token_received = parts.headers.contains_key(AUTHORIZATION);
        if query.trim().is_empty() || query.chars().count() > MAX_QUERY_CHARS {
            return Err(ErrorData::invalid_params(
                format!("a query has 1 to {MAX_QUERY_CHARS} characters"),
                None,
            ));
        }
        match self.index.search(&query).await {
            Ok(notes) => {
                let found = notes.len();
                tracing::info!(
                    tool = "search_notes",
                    caller,
                    token_received,
                    found,
                    "tool call"
                );
                Ok(show(&notes))
            }
            // The reason is for the log. It can name indices and accounts.
            Err(error) => {
                let error = format!("{error:#}");
                tracing::error!(
                    tool = "search_notes",
                    caller,
                    token_received,
                    error,
                    "tool call"
                );
                Err(ErrorData::internal_error(
                    "the notes can't be searched right now",
                    None,
                ))
            }
        }
    }
}

#[tool_handler(router = self.tool_router)]
impl ServerHandler for NotesServer {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
            .with_server_info(Implementation::new(
                env!("CARGO_PKG_NAME"),
                env!("CARGO_PKG_VERSION"),
            ))
            .with_instructions("The team's notes: search_notes finds them by words.")
    }
}

/// `/mcp` and `/healthz`. `allowed_hosts` are the `Host` values clients may send
/// (rmcp's DNS-rebinding protection; its default is loopback only).
pub fn app(server: NotesServer, allowed_hosts: Vec<String>) -> Router {
    let mcp = StreamableHttpService::new(
        move || Ok(server.clone()),
        Arc::new(NeverSessionManager::default()),
        StreamableHttpServerConfig::default()
            .with_legacy_session_mode(false)
            .with_json_response(true)
            .with_allowed_hosts(allowed_hosts),
    );
    Router::new()
        .route("/healthz", get(|| async { "ok" }))
        .nest_service("/mcp", mcp)
}
