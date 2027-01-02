//! Both programs against an OpenSearch that only remembers what it was asked. What the real one
//! lets each account do is checked on a cluster (../../verify.sh).

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::Router;
use axum::body::{Body, Bytes};
use axum::extract::State;
use axum::http::{HeaderMap, Method, Request, StatusCode, Uri};
use http_body_util::BodyExt;
use opensearch_notes::opensearch::{Index, MAX_HITS};
use opensearch_notes::server::{CALLER_HEADER, MAX_QUERY_CHARS, NotesServer, app};
use opensearch_notes::writer::{new_code, read_notes, write_all};
use serde_json::{Value, json};
use tower::ServiceExt;

const HOST: &str = "notes-search.test:8080";

#[derive(Clone, Debug, PartialEq)]
struct Asked {
    method: Method,
    path: String,
    authorization: String,
    body: Value,
}

/// Answers with `answers`, one after the other, and then always with the last one.
#[derive(Clone)]
struct Fake {
    asked: Arc<Mutex<Vec<Asked>>>,
    answers: Arc<Mutex<Vec<(u16, String)>>>,
}

impl Fake {
    async fn start(answers: &[(u16, Value)]) -> (Self, String) {
        let fake = Self {
            asked: Arc::default(),
            answers: Arc::new(Mutex::new(
                answers.iter().map(|(s, v)| (*s, v.to_string())).collect(),
            )),
        };
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let router = Router::new().fallback(answer).with_state(fake.clone());
        tokio::spawn(async move { axum::serve(listener, router).await.unwrap() });
        (fake, url)
    }

    fn asked(&self) -> Vec<Asked> {
        self.asked.lock().unwrap().clone()
    }
}

async fn answer(
    State(fake): State<Fake>,
    method: Method,
    uri: Uri,
    headers: HeaderMap,
    body: Bytes,
) -> (StatusCode, String) {
    fake.asked.lock().unwrap().push(Asked {
        method,
        path: uri.to_string(),
        authorization: headers["authorization"].to_str().unwrap().to_owned(),
        body: serde_json::from_slice(&body).unwrap(),
    });
    let mut answers = fake.answers.lock().unwrap();
    let (status, text) = if answers.len() > 1 {
        answers.remove(0)
    } else {
        answers[0].clone()
    };
    (StatusCode::from_u16(status).unwrap(), text)
}

/// A file of this test alone, deleted at its end.
struct TempFile(PathBuf);

impl TempFile {
    fn new(content: &str) -> Self {
        let name = format!(
            "opensearch-notes-{}-{}",
            std::process::id(),
            new_code().unwrap()
        );
        let path = std::env::temp_dir().join(name);
        std::fs::write(&path, content).unwrap();
        Self(path)
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

fn index(url: &str, token: &TempFile) -> Index {
    Index::new(url, "ex-10-notes", &token.0, None).unwrap()
}

async fn mcp(app: &Router, host: &str, method: &str, params: Value) -> (StatusCode, Value) {
    let body = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
    let request = Request::post("/mcp")
        .header("host", host)
        .header("content-type", "application/json")
        .header("accept", "application/json, text/event-stream")
        .header("mcp-protocol-version", "2025-06-18")
        .header(CALLER_HEADER, "actor/team-a/agent-1")
        .body(Body::from(body.to_string()))
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = response.into_body().collect().await.unwrap().to_bytes();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

async fn search(app: &Router, query: &str) -> Value {
    let params = json!({"name": "search_notes", "arguments": {"query": query}});
    let (status, body) = mcp(app, HOST, "tools/call", params).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    body
}

fn server(url: &str, token: &TempFile) -> Router {
    app(NotesServer::new(index(url, token)), vec![HOST.to_owned()])
}

fn hits(notes: &[(&str, &str, &str)]) -> Value {
    let hits: Vec<_> = notes
        .iter()
        .map(|(id, title, text)| json!({"_id": id, "_score": 1.0, "_source": {"title": title, "text": text}}))
        .collect();
    json!({"hits": {"total": {"value": hits.len()}, "hits": hits}})
}

#[tokio::test]
async fn the_writer_puts_every_note_with_the_code_filled_in() {
    let file = TempFile::new(
        r#"[{"id": "locker", "title": "The locker", "text": "Its code is {code}."},
            {"id": "tides", "title": "Tides", "text": "High water at noon."}]"#,
    );
    let token = TempFile::new("token-1\n");
    let (opensearch, url) = Fake::start(&[(201, json!({}))]).await;

    let notes = read_notes(&file.0, "4f1c-09ae").unwrap();
    write_all(&index(&url, &token), &notes, Duration::ZERO).await;

    let put = |id: &str, body: Value| Asked {
        method: Method::PUT,
        path: format!("/ex-10-notes/_doc/{id}?refresh=true"),
        authorization: "Bearer token-1".into(),
        body,
    };
    assert_eq!(
        opensearch.asked(),
        [
            put(
                "locker",
                json!({"title": "The locker", "text": "Its code is 4f1c-09ae."})
            ),
            put(
                "tides",
                json!({"title": "Tides", "text": "High water at noon."})
            ),
        ]
    );
}

#[tokio::test]
async fn the_writer_tries_again_until_the_index_is_there() {
    let file = TempFile::new(r#"[{"id": "a", "title": "A", "text": "a"}]"#);
    let token = TempFile::new("token-1");
    let missing = json!({"error": {"reason": "no such index [ex-10-notes]"}, "status": 404});
    let (opensearch, url) =
        Fake::start(&[(404, missing), (403, json!({})), (201, json!({}))]).await;
    let notes = read_notes(&file.0, "x").unwrap();
    write_all(&index(&url, &token), &notes, Duration::ZERO).await;
    assert_eq!(opensearch.asked().len(), 3);
}

#[test]
fn notes_that_cannot_be_written_are_refused_before_the_first_request() {
    for bad in [
        r#"[]"#,
        r#"[{"id": "../_search", "title": "A", "text": "a"}]"#,
        r#"[{"title": "no id", "text": "a"}]"#,
        r#"[{"id": "a", "title": "no text"}]"#,
    ] {
        assert!(read_notes(&TempFile::new(bad).0, "x").is_err(), "{bad}");
    }
}

#[test]
fn every_code_is_new() {
    let (a, b) = (new_code().unwrap(), new_code().unwrap());
    assert_ne!(a, b);
    assert_eq!((a.len(), a.as_bytes()[4]), (9, b'-'));
}

#[tokio::test]
async fn offers_one_tool_and_it_only_reads() {
    let token = TempFile::new("token-1");
    let (_, body) = mcp(
        &server("http://unused", &token),
        HOST,
        "tools/list",
        json!({}),
    )
    .await;
    let tools = body["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["name"], "search_notes");
    assert_eq!(tools[0]["annotations"]["readOnlyHint"], true);
}

#[tokio::test]
async fn a_search_returns_each_note_with_its_id() {
    let token = TempFile::new("token-1");
    let found = hits(&[
        ("locker", "The locker", "Its code is 4f1c."),
        ("tides", "Tides", "Noon."),
    ]);
    let (opensearch, url) = Fake::start(&[(200, found)]).await;
    let answer = search(&server(&url, &token), "locker AND code:*").await;
    assert_eq!(
        answer["result"]["content"][0]["text"],
        "[locker] The locker\nIts code is 4f1c.\n\n[tides] Tides\nNoon.\n"
    );
    let asked = &opensearch.asked()[0];
    assert_eq!(
        (asked.method.as_str(), asked.path.as_str()),
        ("POST", "/ex-10-notes/_search")
    );
    assert_eq!(asked.body["size"], MAX_HITS);
    // As it came: a kind of query without operators, so the model can't widen it.
    assert_eq!(
        asked.body["query"]["multi_match"]["query"],
        "locker AND code:*"
    );
}

#[tokio::test]
async fn the_token_is_read_again_for_every_search() {
    let token = TempFile::new("token-1");
    let (opensearch, url) = Fake::start(&[(200, hits(&[]))]).await;
    let app = server(&url, &token);
    let nothing = search(&app, "a").await;
    assert_eq!(
        nothing["result"]["content"][0]["text"],
        "No note has any of these words."
    );
    std::fs::write(&token.0, "token-2").unwrap();
    search(&app, "a").await;
    let tokens: Vec<_> = opensearch
        .asked()
        .into_iter()
        .map(|a| a.authorization)
        .collect();
    assert_eq!(tokens, ["Bearer token-1", "Bearer token-2"]);
}

#[tokio::test]
async fn a_refused_search_is_an_error_without_the_reason() {
    let token = TempFile::new("token-1");
    let reason =
        "no permissions for [indices:data/read/search] and User [name=system:serviceaccount:a:b]";
    let (_, url) = Fake::start(&[(403, json!({"error": {"reason": reason}}))]).await;
    let answer = search(&server(&url, &token), "a").await;
    assert_eq!(
        answer["error"]["message"],
        "the notes can't be searched right now"
    );
    assert!(!answer.to_string().contains("serviceaccount"));
}

#[tokio::test]
async fn queries_that_are_empty_or_too_long_never_reach_opensearch() {
    let token = TempFile::new("token-1");
    let (opensearch, url) = Fake::start(&[(200, hits(&[]))]).await;
    for bad in ["  ".to_owned(), "x".repeat(MAX_QUERY_CHARS + 1)] {
        assert_eq!(
            search(&server(&url, &token), &bad).await["error"]["code"],
            -32602
        );
    }
    assert!(opensearch.asked().is_empty());
}

#[tokio::test]
async fn an_unknown_host_header_is_refused() {
    let token = TempFile::new("token-1");
    let (status, _) = mcp(
        &server("http://unused", &token),
        "evil.example",
        "tools/list",
        json!({}),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}
