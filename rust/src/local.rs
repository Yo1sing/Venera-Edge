use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;

mod categories;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct LocalComic {
    #[serde(default)]
    pub is_missing: bool,
    #[serde(default)]
    pub description: String,
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub tags: Vec<String>,
    pub directory: String,
    pub chapters: Value,
    pub cover: String,
    pub comic_type: i32,
    pub downloaded_chapters: Vec<String>,
    pub created_at: i64,
}

impl LocalComic {
    pub(crate) fn reading_start(&self) -> Option<crate::api::local::ReadingStart> {
        use crate::api::local::ReadingStart;
        let chapters = self.chapters.as_object()?;
        let first = |chapters: &serde_json::Map<String, Value>| {
            chapters
                .keys()
                .position(|id| self.downloaded_chapters.contains(id))
                .and_then(|index| u32::try_from(index + 1).ok())
        };
        if chapters.values().all(Value::is_object) {
            for (index, group) in chapters.values().enumerate() {
                if let Some(chapter) = first(group.as_object()?) {
                    return Some(ReadingStart {
                        chapter,
                        group: u32::try_from(index + 1).ok(),
                    });
                }
            }
            None
        } else {
            first(chapters).map(|chapter| ReadingStart {
                chapter,
                group: None,
            })
        }
    }
}

pub struct LocalLibrary {
    db: Connection,
}

pub(crate) fn row(r: &rusqlite::Row<'_>) -> rusqlite::Result<LocalComic> {
    fn json<T: serde::de::DeserializeOwned>(
        r: &rusqlite::Row<'_>,
        column: &str,
    ) -> rusqlite::Result<T> {
        let index = r.as_ref().column_index(column)?;
        let text: String = r.get(index)?;
        serde_json::from_str(&text).map_err(|e| {
            rusqlite::Error::FromSqlConversionFailure(
                index,
                rusqlite::types::Type::Text,
                Box::new(e),
            )
        })
    }
    Ok(LocalComic {
        is_missing: r.get("is_missing")?,
        description: r.get("description")?,
        id: r.get("id")?,
        title: r.get("title")?,
        subtitle: r.get("subtitle")?,
        tags: json(r, "tags")?,
        directory: r.get("directory")?,
        chapters: json(r, "chapters")?,
        cover: r.get("cover")?,
        comic_type: r.get("comic_type")?,
        downloaded_chapters: json(r, "downloadedChapters")?,
        created_at: r.get::<_, Option<i64>>("created_at")?.unwrap_or(0),
    })
}

pub(crate) fn chapter_ids(chapters: &Value) -> Vec<String> {
    let Some(object) = chapters.as_object() else {
        return Vec::new();
    };
    if object.values().any(|v| !v.is_object()) {
        object
            .iter()
            .filter(|(_, v)| !v.is_object())
            .map(|(k, _)| k.clone())
            .collect()
    } else {
        object
            .values()
            .filter_map(Value::as_object)
            .flat_map(|v| v.keys().cloned())
            .collect()
    }
}

impl LocalLibrary {
    pub(crate) fn relativize_storage(&self, root: &str) -> Result<()> {
        let transaction = self.db.unchecked_transaction()?;
        for comic in self.list("time_desc", None, None)? {
            if let Some(relative) = crate::local_storage::member(root, &comic.directory) {
                self.db.execute(
                    "UPDATE comics SET directory=? WHERE id=? AND comic_type=?",
                    params![relative, comic.id, comic.comic_type],
                )?;
            }
        }
        transaction.commit()?;
        Ok(())
    }
    pub fn open(path: &str) -> Result<Self> {
        let db = Connection::open(path)?;
        db.busy_timeout(std::time::Duration::from_secs(5))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS comics (id TEXT NOT NULL,title TEXT NOT NULL,subtitle TEXT NOT NULL,
            tags TEXT NOT NULL,directory TEXT NOT NULL,chapters TEXT NOT NULL,cover TEXT NOT NULL,comic_type INTEGER NOT NULL,
            downloadedChapters TEXT NOT NULL,created_at INTEGER,PRIMARY KEY(id,comic_type));
            CREATE TABLE IF NOT EXISTS local_missing(id TEXT NOT NULL,comic_type INTEGER NOT NULL,PRIMARY KEY(id,comic_type));
            CREATE TRIGGER IF NOT EXISTS clear_local_missing AFTER DELETE ON comics BEGIN
                DELETE FROM local_missing WHERE id=OLD.id AND comic_type=OLD.comic_type;
            END;")?;
        categories::initialize(&db)?;
        if !has_description(&db)? {
            let migration = rusqlite::Transaction::new_unchecked(
                &db,
                rusqlite::TransactionBehavior::Immediate,
            )?;
            if !has_description(&db)? {
                db.execute(
                    "ALTER TABLE comics ADD COLUMN description TEXT NOT NULL DEFAULT ''",
                    [],
                )?;
            }
            migration.commit()?;
        }
        Ok(Self { db })
    }
    pub fn find(&self, id: &str, comic_type: i32) -> Result<Option<LocalComic>> {
        Ok(self
            .db
            .query_row(
                "SELECT c.*,m.id IS NOT NULL AS is_missing FROM comics c LEFT JOIN local_missing m USING(id,comic_type) WHERE c.id=? AND c.comic_type=?",
                params![id, comic_type],
                row,
            )
            .optional()?)
    }
    pub fn find_name(&self, name: &str) -> Result<Option<LocalComic>> {
        Ok(self
            .db
            .query_row(
                "SELECT c.*,m.id IS NOT NULL AS is_missing FROM comics c LEFT JOIN local_missing m USING(id,comic_type) WHERE title=? OR directory=?",
                params![name, name],
                row,
            )
            .optional()?)
    }
    pub fn next_id(&self, comic_type: i32) -> Result<String> {
        let id: i64 = self.db.query_row(
            "SELECT COALESCE(MAX(CAST(id AS INTEGER)),0)+1 FROM comics WHERE comic_type=?",
            [comic_type],
            |r| r.get(0),
        )?;
        Ok(id.to_string())
    }
    pub fn count(&self) -> Result<u32> {
        Ok(self
            .db
            .query_row("SELECT COUNT(*) FROM comics", [], |r| r.get(0))?)
    }
    pub fn save(&self, comic: LocalComic) -> Result<()> {
        let transaction = self.db.unchecked_transaction()?;
        self.save_row(comic)?;
        transaction.commit()?;
        Ok(())
    }
    pub(crate) fn save_download(&self, comic: LocalComic, token: &str) -> Result<()> {
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS download_commits (token TEXT PRIMARY KEY)",
        )?;
        let transaction = self.db.unchecked_transaction()?;
        self.db.execute(
            "DELETE FROM local_missing WHERE id=? AND comic_type=?",
            params![comic.id, comic.comic_type],
        )?;
        self.save_row(comic)?;
        self.db
            .execute("INSERT OR IGNORE INTO download_commits VALUES (?)", [token])?;
        transaction.commit()?;
        Ok(())
    }
    pub(crate) fn download_committed(&self, token: &str) -> Result<bool> {
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS download_commits (token TEXT PRIMARY KEY)",
        )?;
        Ok(self.db.query_row(
            "SELECT EXISTS(SELECT 1 FROM download_commits WHERE token=?)",
            [token],
            |row| row.get(0),
        )?)
    }
    pub(crate) fn forget_download(&self, token: &str) -> Result<()> {
        self.db
            .execute("DELETE FROM download_commits WHERE token=?", [token])?;
        Ok(())
    }
    fn save_row(&self, mut comic: LocalComic) -> Result<()> {
        if let Some(old) = self.find(&comic.id, comic.comic_type)? {
            if comic.description.is_empty() {
                comic.description = old.description;
            }
            comic.downloaded_chapters.extend(old.downloaded_chapters);
        }
        let mut seen = std::collections::HashSet::new();
        comic.downloaded_chapters.retain(|v| seen.insert(v.clone()));
        ensure!(
            comic.chapters.is_null() || comic.chapters.is_object(),
            "Invalid chapters"
        );
        write_row(&self.db, "comics", &comic)?;
        Ok(())
    }
    pub fn list(
        &self,
        sort: &str,
        keyword: Option<&str>,
        limit: Option<u32>,
    ) -> Result<Vec<LocalComic>> {
        self.list_filtered(sort, keyword, limit, None, false)
    }
    pub fn delete(&self, keys: &[crate::favorites::Key]) -> Result<()> {
        let transaction = self.db.unchecked_transaction()?;
        for key in keys {
            self.db.execute(
                "DELETE FROM comics WHERE id=? AND comic_type=?",
                params![key.id, key.comic_type],
            )?;
        }
        transaction.commit()?;
        Ok(())
    }
    pub fn delete_chapters(&self, id: &str, comic_type: i32, chapters: &[String]) -> Result<()> {
        if chapters.is_empty() {
            return Ok(());
        }
        let mut comic = self
            .find(id, comic_type)?
            .ok_or_else(|| anyhow!("Comic not found"))?;
        comic.downloaded_chapters.retain(|v| !chapters.contains(v));
        if comic.downloaded_chapters.is_empty() {
            self.db.execute(
                "DELETE FROM comics WHERE id=? AND comic_type=?",
                params![id, comic_type],
            )?;
        } else {
            self.db.execute(
                "UPDATE comics SET downloadedChapters=? WHERE id=? AND comic_type=?",
                params![
                    serde_json::to_string(&comic.downloaded_chapters)?,
                    id,
                    comic_type
                ],
            )?;
        }
        Ok(())
    }
    pub fn downloaded(
        &self,
        id: &str,
        comic_type: i32,
        episode: Option<u32>,
        chapters: Option<Value>,
    ) -> Result<bool> {
        let Some(mut comic) = self.find(id, comic_type)? else {
            return Ok(false);
        };
        if comic.is_missing {
            return Ok(false);
        }
        let Some(episode) = episode else {
            return Ok(true);
        };
        if comic.chapters.is_null() {
            return Ok(true);
        }
        if let Some(chapters) = chapters {
            if chapter_ids(&chapters).len() != chapter_ids(&comic.chapters).len() {
                self.db.execute(
                    "UPDATE comics SET chapters=? WHERE id=? AND comic_type=?",
                    params![serde_json::to_string(&chapters)?, id, comic_type],
                )?;
            }
            comic.chapters = chapters;
        }
        Ok(episode
            .checked_sub(1)
            .and_then(|index| chapter_ids(&comic.chapters).get(index as usize).cloned())
            .is_some_and(|id| comic.downloaded_chapters.contains(&id)))
    }
}

fn has_description(db: &Connection) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('comics') WHERE name='description')",
        [],
        |row| row.get(0),
    )?)
}

pub(crate) fn write_row(db: &Connection, table: &str, comic: &LocalComic) -> Result<()> {
    db.execute(&format!("INSERT INTO {table} (id,title,subtitle,tags,directory,chapters,cover,comic_type,downloadedChapters,created_at,description)
        VALUES (?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id,comic_type) DO UPDATE SET
        title=excluded.title,subtitle=excluded.subtitle,tags=excluded.tags,directory=excluded.directory,
        chapters=excluded.chapters,cover=excluded.cover,downloadedChapters=excluded.downloadedChapters,
        created_at=excluded.created_at,description=excluded.description"),
        params![comic.id,comic.title,comic.subtitle,serde_json::to_string(&comic.tags)?,comic.directory,
            serde_json::to_string(&comic.chapters)?,comic.cover,comic.comic_type,serde_json::to_string(&comic.downloaded_chapters)?,comic.created_at,comic.description])?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reads_existing_description_regardless_of_column_order() -> Result<()> {
        let root = tempfile::tempdir()?;
        let path = root.path().join("local.db");
        let db = Connection::open(&path)?;
        db.execute_batch("CREATE TABLE comics (id TEXT,title TEXT,subtitle TEXT,description TEXT,tags TEXT,directory TEXT,chapters TEXT,cover TEXT,comic_type INTEGER,downloadedChapters TEXT,created_at INTEGER,managed_by_app INTEGER DEFAULT 1,PRIMARY KEY(id,comic_type));
            INSERT INTO comics VALUES('1','Book','Author','Summary','[\"Tag\"]','book','null','cover.jpg',0,'[]',123,0);")?;
        drop(db);
        let library = LocalLibrary::open(path.to_str().unwrap())?;
        let comic = library.list("time_desc", None, None)?.pop().unwrap();
        assert_eq!(comic.description, "Summary");
        assert_eq!(comic.tags, ["Tag"]);
        assert_eq!(comic.created_at, 123);
        Ok(())
    }
    #[test]
    fn merges_progress_and_resolves_grouped_chapters() -> Result<()> {
        let db = LocalLibrary::open(":memory:")?;
        let comic = LocalComic {
            is_missing: false,
            description: String::new(),
            id: "2".into(),
            title: "title".into(),
            subtitle: String::new(),
            tags: vec![],
            directory: "folder".into(),
            chapters: serde_json::json!({"first":{"z":"First"},"second":{"a":"Second"}}),
            cover: "cover".into(),
            comic_type: 0,
            downloaded_chapters: vec!["z".into()],
            created_at: 10,
        };
        db.save(comic.clone())?;
        db.save(comic)?;
        assert_eq!(db.find("2", 0)?.unwrap().downloaded_chapters, vec!["z"]);
        assert_eq!(db.next_id(0)?, "3");
        assert!(db.downloaded("2", 0, Some(1), None)?);
        assert!(!db.downloaded("2", 0, Some(2), None)?);
        db.delete_chapters("2", 0, &["z".into()])?;
        assert_eq!(db.count()?, 0);
        Ok(())
    }
}
