//! Writes the notes of a file into the index. The word `{code}` in them becomes a value that is new
//! each time the program starts, so nobody can know it without reading the index, and no model can
//! guess it.

use std::io::Read;
use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result, ensure};

use crate::opensearch::{Index, Note};

pub const PLACEHOLDER: &str = "{code}";

/// The notes of `file`, a JSON list of `{id, title, text}`, with `code` filled in.
pub fn read_notes(file: &Path, code: &str) -> Result<Vec<Note>> {
    let text = std::fs::read(file).with_context(|| format!("read {}", file.display()))?;
    let mut notes: Vec<Note> = serde_json::from_slice(&text).context("the notes")?;
    for note in &mut notes {
        // The id is part of a URL.
        ensure!(
            !note.id.is_empty()
                && note
                    .id
                    .bytes()
                    .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'),
            "a note's id has only a-z, 0-9 and -, not {:?}",
            note.id
        );
        note.text = note.text.replace(PLACEHOLDER, code);
    }
    ensure!(!notes.is_empty(), "there are no notes");
    Ok(notes)
}

/// 32 random bits, like `4f1c-09ae`.
pub fn new_code() -> Result<String> {
    let mut bytes = [0u8; 4];
    std::fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    let [a, b, c, d] = bytes;
    Ok(format!("{a:02x}{b:02x}-{c:02x}{d:02x}"))
}

/// Tries until every note is written. At the first start the index, the grant or OpenSearch itself
/// can still be on its way: a Job of the chart makes the index.
pub async fn write_all(index: &Index, notes: &[Note], pause: Duration) {
    for note in notes {
        while let Err(error) = index.put(note).await {
            tracing::warn!(
                note = note.id,
                error = format!("{error:#}"),
                "not written yet"
            );
            tokio::time::sleep(pause).await;
        }
    }
}
