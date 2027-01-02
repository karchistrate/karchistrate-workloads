//! The two OpenSearch calls of this example: write a note, and search the notes.

use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use reqwest::{Certificate, Client, Method};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// The most notes that one search returns.
pub const MAX_HITS: usize = 5;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Note {
    #[serde(default, skip_serializing)]
    pub id: String,
    pub title: String,
    pub text: String,
}

/// One index, seen with the token of this pod's ServiceAccount.
#[derive(Clone)]
pub struct Index {
    http: Client,
    url: String,
    /// Read for every request: the kubelet replaces the token before its hour is over.
    token_file: PathBuf,
}

impl Index {
    /// With `ca_file` only servers with a certificate of this CA are trusted, and only over HTTPS.
    /// Tests have none.
    pub fn new(
        server: &str,
        name: &str,
        token_file: &Path,
        ca_file: Option<&Path>,
    ) -> Result<Self> {
        let mut http = Client::builder()
            .timeout(Duration::from_secs(15))
            .redirect(reqwest::redirect::Policy::none());
        if let Some(file) = ca_file {
            let ca = std::fs::read(file).with_context(|| format!("read {}", file.display()))?;
            http = http
                .https_only(true)
                .tls_certs_only(Certificate::from_pem_bundle(&ca)?);
        }
        Ok(Self {
            http: http.build()?,
            url: format!("{}/{name}", server.trim_end_matches('/')),
            token_file: token_file.to_owned(),
        })
    }

    /// Creates the note, or replaces the one with this id. Searches find it when this returns.
    pub async fn put(&self, note: &Note) -> Result<()> {
        let path = format!("_doc/{}?refresh=true", note.id);
        self.call(Method::PUT, &path, &serde_json::to_value(note)?)
            .await?;
        Ok(())
    }

    /// The notes that fit best, best first. `query` is only text: `multi_match` has no operators.
    pub async fn search(&self, query: &str) -> Result<Vec<Note>> {
        let body = json!({
            "size": MAX_HITS,
            "query": {"multi_match": {"query": query, "fields": ["title^2", "text"]}},
        });
        let answer = self.call(Method::POST, "_search", &body).await?;
        let hits = answer["hits"]["hits"].as_array().context("no hits.hits")?;
        hits.iter()
            .map(|hit| {
                let mut note: Note = serde_json::from_value(hit["_source"].clone())?;
                note.id = hit["_id"].as_str().context("a hit without _id")?.to_owned();
                Ok(note)
            })
            .collect()
    }

    async fn call(&self, method: Method, path: &str, body: &Value) -> Result<Value> {
        let token = std::fs::read_to_string(&self.token_file)
            .with_context(|| format!("read {}", self.token_file.display()))?;
        let response = self
            .http
            .request(method, format!("{}/{path}", self.url))
            .bearer_auth(token.trim())
            .json(body)
            .send()
            .await
            .context("reach OpenSearch")?;
        let status = response.status();
        let text = response.text().await.context("OpenSearch's answer")?;
        if !status.is_success() {
            bail!("OpenSearch: {status} {}", reason(&text));
        }
        serde_json::from_str(&text).context("OpenSearch's answer isn't JSON")
    }
}

/// What OpenSearch says about an error, or the beginning of an answer in another form (a 401 is text).
fn reason(text: &str) -> String {
    serde_json::from_str::<Value>(text)
        .ok()
        .and_then(|answer| answer["error"]["reason"].as_str().map(str::to_owned))
        .unwrap_or_else(|| text.to_owned())
        .chars()
        .take(300)
        .collect()
}
