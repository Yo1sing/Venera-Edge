use crate::api::{history::ComicKey, read_later::ReadLaterEntry};
use anyhow::{ensure, Result};
use rusqlite::{params, Connection};
use std::{collections::HashMap, path::Path};

const CREATE: &str = "CREATE TABLE read_later (
    id TEXT NOT NULL, comic_type INTEGER NOT NULL, source_key TEXT NOT NULL,
    title TEXT NOT NULL, subtitle TEXT NOT NULL, description TEXT NOT NULL DEFAULT '',
    tags TEXT NOT NULL, cover TEXT NOT NULL, added_at INTEGER NOT NULL,
    PRIMARY KEY (id, comic_type))";

pub struct Queue(Connection);

fn has_table(db: &Connection) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='read_later')",
        [],
        |row| row.get(0),
    )?)
}

pub(crate) fn validate_backup(path: &Path) -> Result<()> {
    let mut db = Connection::open(path)?;
    ensure!(has_table(&db)?, "Missing read_later table");
    Queue::migrate(&mut db)
}

impl Queue {
    pub fn open(path: &str) -> Result<Self> {
        let mut db = Connection::open(path)?;
        if has_table(&db)? {
            Self::migrate(&mut db)?;
        } else {
            db.execute(CREATE, [])?;
        }
        Ok(Self(db))
    }

    fn migrate(db: &mut Connection) -> Result<()> {
        let columns = db
            .prepare("PRAGMA table_info(read_later)")?
            .query_map([], |row| {
                Ok((row.get::<_, String>(1)?, row.get::<_, i32>(5)?))
            })?
            .collect::<rusqlite::Result<HashMap<_, _>>>()?;
        let kind = if columns.contains_key("comic_type") {
            "comic_type"
        } else {
            "type"
        };
        let time = if columns.contains_key("added_at") {
            "added_at"
        } else {
            "added_time"
        };
        ensure!(
            ["id", kind, "source_key", "title", "cover", time]
                .iter()
                .all(|c| columns.contains_key(*c)),
            "Unsupported read_later schema"
        );
        if kind == "comic_type"
            && time == "added_at"
            && columns.get("id") == Some(&1)
            && columns.get(kind) == Some(&2)
            && columns.values().filter(|pk| **pk != 0).count() == 2
            && ["description", "subtitle", "tags"]
                .iter()
                .all(|c| columns.contains_key(*c))
        {
            return Ok(());
        }
        let tx = db.transaction()?;
        tx.execute("ALTER TABLE read_later RENAME TO read_later_legacy", [])?;
        tx.execute(CREATE, [])?;
        let optional = |column: &str, fallback: &str| {
            if columns.contains_key(column) {
                format!("COALESCE({column}, {fallback})")
            } else {
                fallback.to_owned()
            }
        };
        tx.execute(&format!(
            "INSERT INTO read_later (id,comic_type,source_key,title,subtitle,description,tags,cover,added_at)
             SELECT id,{kind},source_key,title,{},{},{},cover,{time} FROM read_later_legacy",
            optional("subtitle", "''"), optional("description", "''"), optional("tags", "'[]'")), [])?;
        tx.execute("DROP TABLE read_later_legacy", [])?;
        tx.commit()?;
        Ok(())
    }

    pub fn list(&self, keyword: &str) -> Result<Vec<ReadLaterEntry>> {
        let mut statement = self.0.prepare(
            "SELECT id, comic_type, source_key, title, subtitle, description, tags, cover, added_at
             FROM read_later WHERE ?1='' OR instr(lower(title),lower(?1))>0
             OR instr(lower(subtitle),lower(?1))>0 OR instr(lower(tags),lower(?1))>0
             ORDER BY added_at DESC, id, comic_type",
        )?;
        let items = statement
            .query_map([keyword.trim()], |row| {
                let tags: String = row.get(6)?;
                Ok(ReadLaterEntry {
                    id: row.get(0)?,
                    comic_type: row.get(1)?,
                    source_key: row.get(2)?,
                    title: row.get(3)?,
                    subtitle: row.get(4)?,
                    description: row.get(5)?,
                    tags: serde_json::from_str(&tags).map_err(|err| {
                        rusqlite::Error::FromSqlConversionFailure(
                            6,
                            rusqlite::types::Type::Text,
                            Box::new(err),
                        )
                    })?,
                    cover: row.get(7)?,
                    added_at: row.get(8)?,
                })
            })?
            .collect::<rusqlite::Result<_>>()?;
        Ok(items)
    }

    pub fn contains(&self, id: &str, kind: i32) -> Result<bool> {
        Ok(self.0.query_row(
            "SELECT EXISTS(SELECT 1 FROM read_later WHERE id=? AND comic_type=?)",
            params![id, kind],
            |row| row.get(0),
        )?)
    }

    pub fn add(&mut self, items: &[ReadLaterEntry]) -> Result<bool> {
        let tx = self.0.transaction()?;
        let mut changed = false;
        for item in items {
            changed |= tx.execute(
                "INSERT INTO read_later (id,comic_type,source_key,title,subtitle,description,tags,cover,added_at)
                 VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id,comic_type) DO NOTHING",
                params![item.id, item.comic_type, item.source_key, item.title, item.subtitle,
                        item.description, serde_json::to_string(&item.tags)?, item.cover, item.added_at],
            )? > 0;
        }
        tx.commit()?;
        Ok(changed)
    }

    pub fn remove(&mut self, keys: &[ComicKey]) -> Result<bool> {
        let tx = self.0.transaction()?;
        let mut changed = false;
        for key in keys {
            changed |= tx.execute(
                "DELETE FROM read_later WHERE id=? AND comic_type=?",
                params![key.id, key.comic_type],
            )? > 0;
        }
        tx.commit()?;
        Ok(changed)
    }

    pub fn clear(&mut self) -> Result<bool> {
        Ok(self.0.execute("DELETE FROM read_later", [])? > 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn migrates_prime_queue_and_preserves_order_across_bulk_edits() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().join("read_later.db");
        let db = Connection::open(&path)?;
        db.execute_batch(
            "CREATE TABLE read_later(
            id TEXT, type INTEGER, source_key TEXT, title TEXT, cover TEXT, added_time INTEGER,
            PRIMARY KEY(id,type));
            INSERT INTO read_later VALUES ('42',0,'local','第一卷','a.jpg',1)",
        )?;
        drop(db);
        validate_backup(&path)?;
        let mut queue = Queue::open(path.to_str().unwrap())?;
        let old = queue.list("一")?.pop().unwrap();
        assert_eq!(old.title, "第一卷");
        assert!(old.tags.is_empty());
        let other = ReadLaterEntry {
            comic_type: 27,
            source_key: "online".into(),
            added_at: 2,
            tags: vec!["奇幻".into()],
            subtitle: "Writer".into(),
            ..old.clone()
        };
        assert!(queue.add(&[old.clone(), other.clone()])?);
        assert!(!queue.add(std::slice::from_ref(&other))?);
        assert_eq!(queue.list("")?, vec![other.clone(), old.clone()]);
        assert_eq!(queue.list("writer")?, vec![other.clone()]);
        assert_eq!(queue.list("奇幻")?, vec![other.clone()]);
        assert!(queue.list("%")?.is_empty());
        let keys = [
            ComicKey {
                id: old.id.clone(),
                comic_type: 0,
            },
            ComicKey {
                id: other.id.clone(),
                comic_type: 27,
            },
        ];
        assert!(queue.remove(&keys)?);
        assert!(!queue.contains("42", 0)?);
        assert!(queue.add(&[old.clone(), other.clone()])?);
        drop(queue);
        let mut reopened = Queue::open(path.to_str().unwrap())?;
        assert_eq!(reopened.list("")?, vec![other, old]);
        assert!(reopened.clear()?);
        assert!(!reopened.clear()?);
        Ok(())
    }
}
