use crate::backup_storage::Database;
use anyhow::{ensure, Result};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::sync::Arc;

pub struct ReadingDaySlice {
    pub day: String,
    pub seconds: i64,
    pub end_ms: i64,
}

pub(crate) fn validate_backup(db: &Connection) -> Result<()> {
    db.prepare("SELECT day, comic_id, comic_type, title, author, cover, duration_seconds, last_read_at FROM reading_statistics LIMIT 0")?;
    let mut stmt = db.prepare(
        "SELECT name FROM pragma_table_info('reading_statistics') WHERE pk > 0 ORDER BY pk",
    )?;
    let keys = stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    ensure!(
        keys == ["day", "comic_id", "comic_type"],
        "Invalid reading statistics primary key"
    );
    Ok(())
}

#[flutter_rust_bridge::frb(opaque)]
pub struct ReadingStatisticsStore {
    inner: Arc<Database<Connection>>,
}

impl ReadingStatisticsStore {
    pub fn open(path: String) -> Result<Self> {
        let inner = Database::new(path, |path| {
            let db = Connection::open(path)?;
            // Preserve Prime's schema so imported backups can be opened directly.
            db.execute_batch(
                "CREATE TABLE IF NOT EXISTS reading_statistics (
                    day TEXT NOT NULL, comic_id TEXT NOT NULL, comic_type INTEGER NOT NULL,
                    title TEXT NOT NULL, author TEXT NOT NULL, cover TEXT NOT NULL,
                    duration_seconds INTEGER NOT NULL DEFAULT 0, last_read_at INTEGER NOT NULL,
                    PRIMARY KEY(day, comic_id, comic_type)
                );",
            )?;
            Ok(db)
        })?;
        Ok(Self { inner })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn record(
        &self,
        id: String,
        comic_type: i32,
        title: String,
        author: String,
        cover: String,
        slices: Vec<ReadingDaySlice>,
    ) -> Result<()> {
        self.inner.with(|db| {
            let tx = db.transaction()?;
            for slice in slices {
                ensure!(slice.seconds > 0, "Reading duration must be positive");
                tx.execute(
                    "INSERT INTO reading_statistics
                        (day, comic_id, comic_type, title, author, cover, duration_seconds, last_read_at)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                     ON CONFLICT(day, comic_id, comic_type) DO UPDATE SET
                        duration_seconds = duration_seconds + excluded.duration_seconds,
                        title = CASE WHEN excluded.last_read_at >= last_read_at THEN excluded.title ELSE title END,
                        author = CASE WHEN excluded.last_read_at >= last_read_at THEN excluded.author ELSE author END,
                        cover = CASE WHEN excluded.last_read_at >= last_read_at THEN excluded.cover ELSE cover END,
                        last_read_at = MAX(last_read_at, excluded.last_read_at)",
                    params![slice.day, id, comic_type, title, author, cover, slice.seconds, slice.end_ms],
                )?;
            }
            tx.commit()?;
            Ok(())
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn summary(&self, from_day: String, through_day: String) -> Result<String> {
        self.inner.with(|db| {
            let tx = db.transaction()?;
            let total: i64 = tx.query_row(
                "SELECT COALESCE(SUM(duration_seconds), 0) FROM reading_statistics",
                [],
                |r| r.get(0),
            )?;
            let mut days = serde_json::Map::new();
            {
                let mut query = tx.prepare(
                    "SELECT day, SUM(duration_seconds) FROM reading_statistics
                    WHERE day BETWEEN ?1 AND ?2 GROUP BY day",
                )?;
                let mut rows = query.query(params![from_day, through_day])?;
                while let Some(row) = rows.next()? {
                    days.insert(row.get(0)?, Value::from(row.get::<_, i64>(1)?));
                }
            }
            Ok(json!({"total": total, "days": days}).to_string())
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn comics(&self) -> Result<String> {
        self.inner.with(|db| {
            // SQLite takes the metadata columns from the row with MAX(last_read_at).
            let mut stmt = db.prepare(
                "SELECT comic_id, comic_type, title, author, day,
                SUM(duration_seconds), MAX(last_read_at) FROM reading_statistics
                GROUP BY comic_type, comic_id ORDER BY MAX(last_read_at) DESC, title, comic_id",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok(json!({
                    "id": row.get::<_, String>(0)?, "type": row.get::<_, i32>(1)?,
                    "title": row.get::<_, String>(2)?, "author": row.get::<_, String>(3)?,
                    "day": row.get::<_, String>(4)?, "seconds": row.get::<_, i64>(5)?,
                    "last": row.get::<_, i64>(6)?,
                }))
            })?;
            Ok(serde_json::to_string(
                &rows.collect::<rusqlite::Result<Vec<_>>>()?,
            )?)
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn delete_comic(&self, id: String, comic_type: i32) -> Result<()> {
        self.inner.with(|db| {
            db.execute(
                "DELETE FROM reading_statistics WHERE comic_id = ?1 AND comic_type = ?2",
                params![id, comic_type],
            )?;
            Ok(())
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn clear(&self) -> Result<()> {
        self.inner.with(|db| {
            db.execute("DELETE FROM reading_statistics", [])?;
            Ok(())
        })
    }

    #[flutter_rust_bridge::frb(sync)]
    pub fn close(&self) {
        self.inner.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_failed_midnight_write_rolls_back_the_whole_session() -> Result<()> {
        let store = ReadingStatisticsStore::open(":memory:".into())?;
        let slice = |day: &str, seconds, end_ms| ReadingDaySlice {
            day: day.into(),
            seconds,
            end_ms,
        };
        assert!(store
            .record(
                "book".into(),
                2,
                "Title".into(),
                "".into(),
                "".into(),
                vec![slice("2026-11-26", 15, 50), slice("2026-11-27", -5, 70)]
            )
            .is_err());
        let summary: Value =
            serde_json::from_str(&store.summary("2026-11-20".into(), "2026-11-27".into())?)?;
        assert_eq!(summary, json!({"total": 0, "days": {}}));
        store.inner.with(|db| validate_backup(db))?;
        store.close();
        Ok(())
    }
}
