use crate::{api::history::ComicKey, backup_storage::Database, read_later::Queue};
use anyhow::Result;
use std::sync::Arc;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReadLaterEntry {
    pub id: String,
    pub comic_type: i32,
    pub source_key: String,
    pub title: String,
    pub subtitle: String,
    pub description: String,
    pub tags: Vec<String>,
    pub cover: String,
    pub added_at: i64,
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ReadLaterStore {
    inner: Arc<Database<Queue>>,
}

impl ReadLaterStore {
    pub fn open(path: String) -> Result<Self> {
        Ok(Self {
            inner: Database::new(path, Queue::open)?,
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn list(&self, keyword: String) -> Result<Vec<ReadLaterEntry>> {
        self.inner.with(|queue| queue.list(&keyword))
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn contains(&self, id: String, comic_type: i32) -> Result<bool> {
        self.inner.with(|queue| queue.contains(&id, comic_type))
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn add(&self, entries: Vec<ReadLaterEntry>) -> Result<bool> {
        self.inner.with(|queue| queue.add(&entries))
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn remove(&self, keys: Vec<ComicKey>) -> Result<bool> {
        self.inner.with(|queue| queue.remove(&keys))
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn clear(&self) -> Result<bool> {
        self.inner.with(|queue| queue.clear())
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn close(&self) {
        self.inner.close();
    }
}
