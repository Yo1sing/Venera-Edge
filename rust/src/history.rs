use crate::api::history::{ComicKey, HistoryEntry};
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension, Row, TransactionBehavior};

const CREATE_HISTORY: &str = "CREATE TABLE IF NOT EXISTS history (
    id TEXT, title TEXT, subtitle TEXT, cover TEXT, time INT, type INT,
    ep INT, page INT, readEpisode TEXT, max_page INT, chapter_group INT, book_completed INT,
    PRIMARY KEY (id, type))";

fn history_schema(db: &Connection) -> rusqlite::Result<(bool, bool, bool)> {
    db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('history') WHERE name='chapter_group'),
                EXISTS(SELECT 1 FROM pragma_table_info('history') WHERE name='type' AND pk>0),
                EXISTS(SELECT 1 FROM pragma_table_info('history') WHERE name='book_completed')",
        [],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )
}

pub struct History {
    pub(crate) db: Connection,
}

fn entry(row: &Row) -> rusqlite::Result<HistoryEntry> {
    Ok(HistoryEntry {
        id: row.get("id")?,
        title: row.get("title")?,
        subtitle: row.get("subtitle")?,
        cover: row.get("cover")?,
        time_ms: row.get("time")?,
        comic_type: row.get("type")?,
        episode: row.get("ep")?,
        page: row.get("page")?,
        read_episodes: row
            .get::<_, String>("readEpisode")?
            .split(',')
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect(),
        max_page: row.get("max_page")?,
        chapter_group: row.get("chapter_group")?,
        book_completed: row.get("book_completed")?,
    })
}

impl History {
    pub(crate) fn update_cover(
        &self,
        id: &str,
        kind: i32,
        previous: &str,
        cover: &str,
    ) -> Result<()> {
        self.db.execute(
            "UPDATE history SET cover=? WHERE id=? AND type=? AND cover=?",
            params![cover, id, kind, previous],
        )?;
        Ok(())
    }
    pub fn open(path: &str) -> Result<Self> {
        let mut db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(5))?;
        db.execute_batch(CREATE_HISTORY)?;
        if history_schema(&db)? != (true, true, true) {
            let transaction = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            let (has_group, has_source_key, has_completion) = history_schema(&transaction)?;
            if !has_group {
                transaction.execute_batch("ALTER TABLE history ADD COLUMN chapter_group INT;")?;
            }
            if !has_completion {
                transaction.execute_batch("ALTER TABLE history ADD COLUMN book_completed INT;")?;
            }
            if !has_source_key {
                transaction
                    .execute_batch("ALTER TABLE history RENAME TO history_before_source_key")?;
                transaction.execute_batch(CREATE_HISTORY)?;
                transaction.execute_batch(
                    "INSERT INTO history
                     SELECT id,title,subtitle,cover,time,type,ep,page,readEpisode,max_page,chapter_group,book_completed
                     FROM history_before_source_key;
                     DROP TABLE history_before_source_key;",
                )?;
            }
            transaction.commit()?;
        }
        let history = Self { db };
        history.init_image_favorites()?;
        Ok(history)
    }

    pub fn save(&mut self, item: &HistoryEntry) -> Result<()> {
        self.db.execute(
            "INSERT INTO history (id,title,subtitle,cover,time,type,ep,page,readEpisode,max_page,chapter_group,book_completed)
             VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
             ON CONFLICT(id,type) DO UPDATE SET title=excluded.title,subtitle=excluded.subtitle,
                cover=excluded.cover,time=excluded.time,ep=excluded.ep,page=excluded.page,
                readEpisode=excluded.readEpisode,max_page=excluded.max_page,chapter_group=excluded.chapter_group,
                book_completed=CASE WHEN history.book_completed THEN 1
                                    ELSE COALESCE(excluded.book_completed, history.book_completed) END",
            params![item.id,item.title,item.subtitle,item.cover,item.time_ms,item.comic_type,item.episode,item.page,item.read_episodes.join(","),item.max_page,item.chapter_group,item.book_completed],
        )?;
        Ok(())
    }

    pub fn find(&self, id: &str, comic_type: i32) -> Result<Option<HistoryEntry>> {
        Ok(self
            .db
            .query_row(
                "SELECT * FROM history WHERE id=? AND type=?",
                params![id, comic_type],
                entry,
            )
            .optional()?)
    }

    pub fn update_metadata(
        &self,
        item: &HistoryEntry,
        title: &str,
        subtitle: &str,
        cover: &str,
    ) -> Result<bool> {
        Ok(self.db.execute(
            "UPDATE history SET title=?, subtitle=?, cover=? WHERE id=? AND type=?",
            params![title, subtitle, cover, item.id, item.comic_type],
        )? != 0)
    }

    pub fn list(&self, limit: Option<u32>) -> Result<Vec<HistoryEntry>> {
        let mut statement = self
            .db
            .prepare("SELECT * FROM history ORDER BY time DESC, id, type LIMIT ?")?;
        let rows = statement.query_map([limit.map(i64::from).unwrap_or(-1)], entry)?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    pub fn count(&self) -> Result<u32> {
        Ok(self
            .db
            .query_row("SELECT count(*) FROM history", [], |r| r.get(0))?)
    }

    pub fn delete(&mut self, keys: Vec<ComicKey>) -> Result<()> {
        let transaction = self.db.transaction()?;
        for key in keys {
            transaction.execute(
                "DELETE FROM history WHERE id=? AND type=?",
                params![key.id, key.comic_type],
            )?;
        }
        transaction.commit()?;
        Ok(())
    }

    pub fn clear(&self) -> Result<()> {
        self.db.execute("DELETE FROM history", [])?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restore_of_single_key_backup_migrates_live_history_handle() -> Result<()> {
        let source = tempfile::tempdir()?;
        let destination = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let legacy = Connection::open(source.path().join("history.db"))?;
        legacy.execute_batch(
            "CREATE TABLE history (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, cover TEXT,
                time INT, type INT, ep INT, page INT, readEpisode TEXT, max_page INT, chapter_group INT);
             INSERT INTO history VALUES ('shared','title','','',10,7,1,3,'2-1',10,2);",
        )?;
        drop(legacy);
        let from = source.path().to_str().unwrap();
        let to = destination.path().to_str().unwrap();
        let cache = cache.path().to_str().unwrap();
        crate::settings::save(
            from,
            serde_json::json!({"settings": {}, "searchHistory": []}),
        )?;
        let backup = crate::backup::export(from, cache, false)?;
        let live = crate::api::history::HistoryStore::open(format!("{to}/history.db"))?;
        crate::backup::prepare(&backup, cache, None)?
            .unwrap()
            .apply_checked(to, None)?;
        let original = live.find("shared".into(), 7)?.unwrap();
        assert_eq!(original.chapter_group, Some(2));
        assert_eq!(original.book_completed, None);
        let mut second = original.clone();
        second.comic_type = 8;
        second.book_completed = Some(true);
        live.save(second.clone())?;
        assert_eq!(live.list(None)?, vec![original, second]);
        Ok(())
    }

    #[test]
    fn migrates_legacy_database_and_preserves_progress() -> Result<()> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("history.db");
        let path = path.to_str().unwrap();
        let db = Connection::open(path)?;
        db.execute_batch("CREATE TABLE history (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, cover TEXT, time INT, type INT, ep INT, page INT, readEpisode TEXT, max_page INT);
            INSERT INTO history VALUES ('id','title','author','cover',100,123,2,5,'1,2',30);")?;
        drop(db);
        let mut history = History::open(path)?;
        let mut record = history.find("id", 123)?.unwrap();
        assert_eq!(record.read_episodes, vec!["1", "2"]);
        assert_eq!(record.page, 5);
        assert_eq!(record.chapter_group, None);
        assert_eq!(record.book_completed, None);
        record.chapter_group = Some(2);
        record.page = 8;
        history.save(&record)?;
        let mut other_source = record.clone();
        other_source.comic_type = 124;
        other_source.page = 1;
        history.save(&other_source)?;
        record.book_completed = Some(true);
        history.save(&record)?;
        let mut reread = record.clone();
        reread.book_completed = Some(false);
        history.save(&reread)?;
        drop(history);
        let mut history = History::open(path)?;
        assert_eq!(
            history.list(Some(20))?,
            vec![record.clone(), other_source.clone()]
        );
        assert_eq!(history.find("id", 123)?, Some(record));
        assert_eq!(history.find("id", 124)?, Some(other_source));
        history.delete(vec![ComicKey {
            id: "id".into(),
            comic_type: 124,
        }])?;
        assert_eq!(history.count()?, 1);
        history.delete(vec![ComicKey {
            id: "id".into(),
            comic_type: 123,
        }])?;
        assert_eq!(history.count()?, 0);
        Ok(())
    }
}
