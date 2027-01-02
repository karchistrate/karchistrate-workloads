//! Example 10-opensearch-notes: [`writer`] puts a tenant's notes into OpenSearch, and [`server`]
//! lets agents search them over MCP. Each runs with a ServiceAccount of its own, and OpenSearch
//! decides what each may do. Nothing in here does.

pub mod opensearch;
pub mod server;
pub mod writer;
