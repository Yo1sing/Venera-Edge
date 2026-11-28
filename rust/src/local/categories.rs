use super::{row, LocalComic, LocalLibrary};
use crate::api::{history::ComicKey, local::LocalCategory};
use anyhow::{ensure, Result};
use rusqlite::{params, Connection, Transaction, TransactionBehavior};
use std::{collections::HashSet, hash::Hash};

const PLACEMENTS: &str = "FROM comics c LEFT JOIN local_placement p
    ON p.comic_id=c.id AND p.comic_type=c.comic_type";
const MANUAL_ORDER: &str = "p.position IS NULL, p.position, c.created_at DESC, c.id, c.comic_type";

pub(super) fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS local_folders (
             id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, position INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS local_placement (
             comic_id TEXT NOT NULL, comic_type INTEGER NOT NULL, folder INTEGER, position INTEGER NOT NULL,
             PRIMARY KEY(comic_id,comic_type));
         CREATE TRIGGER IF NOT EXISTS local_placement_cleanup AFTER DELETE ON comics BEGIN
             DELETE FROM local_placement WHERE comic_id=OLD.id AND comic_type=OLD.comic_type;
         END;",
    )?;
    Ok(())
}

/// Reorder only the slots visible to the caller. Hidden or newly added entries retain their slots.
fn reorder_subset<T: Clone + Eq + Hash>(all: &mut [T], requested: &[T]) -> Result<()> {
    let selected: HashSet<_> = requested.iter().collect();
    ensure!(
        selected.len() == requested.len(),
        "Duplicate entry in order"
    );
    let mut next = requested.iter();
    for item in all {
        if selected.contains(&*item) {
            *item = next.next().unwrap().clone();
        }
    }
    ensure!(next.next().is_none(), "An entry no longer exists");
    Ok(())
}

impl LocalLibrary {
    fn category_transaction(&self) -> Result<Transaction<'_>> {
        Ok(Transaction::new_unchecked(
            &self.db,
            TransactionBehavior::Immediate,
        )?)
    }

    pub(crate) fn list_filtered(
        &self,
        sort: &str,
        keyword: Option<&str>,
        limit: Option<u32>,
        folder: Option<i64>,
        uncategorized: bool,
    ) -> Result<Vec<LocalComic>> {
        ensure!(
            !(uncategorized && folder.is_some()),
            "Conflicting category filters"
        );
        let order = match sort {
            "custom" => MANUAL_ORDER,
            "name" => "c.title DESC, c.id, c.comic_type",
            "time_asc" => "c.created_at ASC, c.id, c.comic_type",
            _ => "c.created_at DESC, c.id, c.comic_type",
        };
        let query = format!(
            "SELECT c.*, EXISTS(SELECT 1 FROM local_missing m WHERE m.id=c.id AND m.comic_type=c.comic_type)
             AS is_missing {PLACEMENTS}
             WHERE (?1 IS NULL OR c.title LIKE ?1 OR c.tags LIKE ?1 OR c.subtitle LIKE ?1)
             AND (?2 IS NULL OR p.folder=?2) AND (NOT ?3 OR p.folder IS NULL)
             ORDER BY {order} LIMIT ?4"
        );
        let mut statement = self.db.prepare(&query)?;
        let results = statement.query_map(
            params![
                keyword.map(|v| format!("%{v}%")),
                folder,
                uncategorized,
                limit.map(i64::from).unwrap_or(-1)
            ],
            row,
        )?;
        Ok(results.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn categories(&self) -> Result<Vec<LocalCategory>> {
        let mut stmt = self
            .db
            .prepare("SELECT id,name FROM local_folders ORDER BY position,id")?;
        let folders = stmt.query_map([], |r| {
            Ok(LocalCategory {
                id: r.get(0)?,
                name: r.get(1)?,
            })
        })?;
        Ok(folders.collect::<rusqlite::Result<_>>()?)
    }

    pub(crate) fn create_category(&self, name: &str) -> Result<()> {
        let name = name.trim();
        ensure!(!name.is_empty(), "Empty category name");
        self.db.execute(
            "INSERT INTO local_folders (name,position)
             SELECT ?1,COALESCE(MAX(position),-1)+1 FROM local_folders",
            [name],
        )?;
        Ok(())
    }

    pub(crate) fn rename_category(&self, id: i64, name: &str) -> Result<()> {
        let name = name.trim();
        ensure!(!name.is_empty(), "Empty category name");
        let changed = self.db.execute(
            "UPDATE local_folders SET name=? WHERE id=?",
            params![name, id],
        )?;
        ensure!(changed == 1, "Category no longer exists");
        Ok(())
    }

    pub(crate) fn delete_category(&self, id: i64) -> Result<()> {
        let tx = self.category_transaction()?;
        let changed = tx.execute("DELETE FROM local_folders WHERE id=?", [id])?;
        ensure!(changed == 1, "Category no longer exists");
        tx.execute(
            "UPDATE local_placement SET folder=NULL WHERE folder=?",
            [id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn order_categories(&self, ids: &[i64]) -> Result<()> {
        let tx = self.category_transaction()?;
        let mut order: Vec<_> = self.categories()?.into_iter().map(|c| c.id).collect();
        reorder_subset(&mut order, ids)?;
        {
            let mut update = tx.prepare("UPDATE local_folders SET position=? WHERE id=?")?;
            for (position, id) in order.into_iter().enumerate() {
                update.execute(params![position as i64, id])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn move_comics(&self, keys: &[ComicKey], folder: Option<i64>) -> Result<()> {
        let tx = self.category_transaction()?;
        if let Some(id) = folder {
            let exists: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM local_folders WHERE id=?)",
                [id],
                |r| r.get(0),
            )?;
            ensure!(exists, "Category no longer exists");
        }
        let mut position: i64 = tx.query_row(
            "SELECT COALESCE(MAX(position),-1)+1 FROM local_placement",
            [],
            |r| r.get(0),
        )?;
        {
            let mut current = tx.prepare(&format!(
                "SELECT p.folder {PLACEMENTS} WHERE c.id=? AND c.comic_type=?"
            ))?;
            let mut update = tx.prepare(
                "INSERT INTO local_placement(comic_id,comic_type,folder,position) VALUES (?,?,?,?)
                 ON CONFLICT(comic_id,comic_type) DO UPDATE SET folder=excluded.folder,position=excluded.position",
            )?;
            for key in keys {
                let previous: Option<i64> =
                    current.query_row(params![key.id, key.comic_type], |r| r.get(0))?;
                if previous != folder {
                    update.execute(params![key.id, key.comic_type, folder, position])?;
                    position += 1;
                }
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub(crate) fn order_comics(&self, keys: &[ComicKey]) -> Result<()> {
        if keys.is_empty() {
            return Ok(());
        }
        let tx = self.category_transaction()?;
        let mut order: Vec<(String, i32)> = tx
            .prepare(&format!(
                "SELECT c.id,c.comic_type {PLACEMENTS} ORDER BY {MANUAL_ORDER}"
            ))?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        let requested: Vec<_> = keys.iter().map(|k| (k.id.clone(), k.comic_type)).collect();
        reorder_subset(&mut order, &requested)?;
        {
            let mut update = tx.prepare(
                "INSERT INTO local_placement(comic_id,comic_type,folder,position) VALUES (?,?,NULL,?)
                 ON CONFLICT(comic_id,comic_type) DO UPDATE SET position=excluded.position
                 WHERE position<>excluded.position",
            )?;
            for (position, (id, comic_type)) in order.into_iter().enumerate() {
                update.execute(params![id, comic_type, position as i64])?;
            }
        }
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(id: &str, comic_type: i32) -> ComicKey {
        ComicKey {
            id: id.into(),
            comic_type,
        }
    }

    fn order(db: &LocalLibrary, folder: Option<i64>, unfiled: bool) -> Result<Vec<(String, i32)>> {
        Ok(db
            .list_filtered("custom", None, None, folder, unfiled)?
            .into_iter()
            .map(|c| (c.id, c.comic_type))
            .collect())
    }

    #[test]
    fn upgrade_virtual_moves_and_partial_order_survive_reopening() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let path = tmp.path().join("local.db");
        let path = path.to_str().unwrap();
        let directory = tmp.path().join("downloaded.book");
        std::fs::create_dir(&directory)?;
        std::fs::write(directory.join("page.jpg"), b"original")?;
        // This is an existing Edge library with no virtual-category tables.
        let old = Connection::open(path)?;
        old.execute_batch(
            "CREATE TABLE comics (id TEXT,title TEXT,subtitle TEXT,tags TEXT,directory TEXT,
            chapters TEXT,cover TEXT,comic_type INTEGER,downloadedChapters TEXT,created_at INTEGER,
            PRIMARY KEY(id,comic_type))",
        )?;
        for (id, ty, created) in [("a", 1, 4), ("a", 2, 3), ("b", 1, 2), ("c", 1, 1)] {
            old.execute(
                "INSERT INTO comics VALUES (?1,?1,'','[]',?2,'null','page.jpg',?3,'[]',?4)",
                params![id, directory.to_str(), ty, created],
            )?;
        }
        drop(old);

        let db = LocalLibrary::open(path)?;
        assert_eq!(db.count()?, 4);
        assert!(db.categories()?.is_empty());
        assert_eq!(order(&db, None, true)?.len(), 4);
        db.create_category(" First ")?;
        db.create_category("Second")?;
        db.create_category("Third")?;
        assert!(db.create_category(" First ").is_err());
        assert!(db.create_category(" ").is_err());
        let folders = db.categories()?;
        let (first, second, third) = (folders[0].id, folders[1].id, folders[2].id);
        assert_eq!(folders[0].name, "First");
        db.rename_category(second, "Renamed")?;
        db.order_categories(&[third, first])?;
        assert_eq!(
            db.categories()?
                .into_iter()
                .map(|f| f.id)
                .collect::<Vec<_>>(),
            [third, second, first]
        );
        db.move_comics(&[key("a", 1), key("b", 1)], Some(first))?;
        assert!(db
            .move_comics(&[key("b", 1), key("gone", 1)], Some(second))
            .is_err());
        assert!(db.move_comics(&[key("b", 1)], Some(999)).is_err());
        let sorted = [key("a", 1), key("a", 2), key("b", 1), key("c", 1)];
        db.order_comics(&sorted)?;
        // Only the two assigned, visible comics change places.
        db.order_comics(&[key("b", 1), key("a", 1)])?;
        assert!(db.order_comics(&[key("c", 1), key("gone", 2)]).is_err());
        assert!(db.order_comics(&[key("c", 1), key("c", 1)]).is_err());
        db.db.execute_batch("PRAGMA recursive_triggers=ON")?;
        db.save(db.find("a", 1)?.unwrap())?;
        drop(db);

        let db = LocalLibrary::open(path)?;
        let expected = vec![
            ("b".into(), 1),
            ("a".into(), 2),
            ("a".into(), 1),
            ("c".into(), 1),
        ];
        assert_eq!(order(&db, None, false)?, expected);
        assert_eq!(
            order(&db, Some(first), false)?,
            [("b".into(), 1), ("a".into(), 1)]
        );
        assert_eq!(order(&db, None, true)?, [("a".into(), 2), ("c".into(), 1)]);
        assert_eq!(
            db.list_filtered("custom", Some("a"), None, Some(first), false)?
                .len(),
            1
        );
        assert_eq!(db.categories()?[1].name, "Renamed");
        db.delete_category(first)?;
        assert_eq!(order(&db, None, true)?, expected);
        let comic = db.find("a", 1)?.unwrap();
        assert_eq!(std::path::Path::new(&comic.directory), directory);
        assert_eq!(std::fs::read(directory.join(comic.cover))?, b"original");

        db.move_comics(&[key("c", 1)], Some(second))?;
        let removed = db.find("c", 1)?.unwrap();
        db.delete(&[crate::favorites::Key {
            id: "c".into(),
            comic_type: 1,
        }])?;
        db.save(removed)?;
        assert!(order(&db, Some(second), false)?.is_empty());
        Ok(())
    }
}
