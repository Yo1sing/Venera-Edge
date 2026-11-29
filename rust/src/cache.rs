use anyhow::{ensure, Context, Result};
use rusqlite::{params, Connection, OptionalExtension};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Weak},
    time::{SystemTime, UNIX_EPOCH},
};

const DAY_MS: i64 = 24 * 60 * 60 * 1000;
const WEEK_MS: i64 = 7 * DAY_MS;

pub fn shared(
    data_path: &str,
    cache_path: &str,
) -> Result<std::sync::Arc<std::sync::Mutex<Cache>>> {
    use std::sync::{Arc, Mutex, OnceLock, Weak};
    type Stores = std::collections::HashMap<(String, String), Weak<Mutex<Cache>>>;
    static STORES: OnceLock<Mutex<Stores>> = OnceLock::new();
    let mut stores = STORES
        .get_or_init(Default::default)
        .lock()
        .map_err(|_| anyhow::anyhow!("Cache registry poisoned"))?;
    let key = (data_path.to_owned(), cache_path.to_owned());
    if let Some(store) = stores.get(&key).and_then(Weak::upgrade) {
        return Ok(store);
    }
    let store = Arc::new(Mutex::new(Cache::open(data_path, cache_path)?));
    stores.insert(key, Arc::downgrade(&store));
    Ok(store)
}

pub(crate) fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

pub struct Cache {
    db: Connection,
    root: PathBuf,
    bucket: u32,
    pub size: u64,
    pub limit: u64,
    retention_ms: Option<i64>,
    image_loads: HashMap<String, Weak<tokio::sync::Mutex<()>>>,
}

impl Cache {
    pub fn open(data_path: &str, cache_path: &str) -> Result<Self> {
        fs::create_dir_all(data_path)?;
        let root = Path::new(cache_path).join("cache");
        fs::create_dir_all(&root)?;
        let mut db = Connection::open(Path::new(data_path).join("cache.db"))?;
        db.busy_timeout(std::time::Duration::from_secs(5))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS cache (key TEXT PRIMARY KEY NOT NULL, dir TEXT NOT NULL, name TEXT NOT NULL, expires INTEGER NOT NULL, type TEXT);")?;
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for column in ["last_access", "ttl_ms"] {
            let present: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM pragma_table_info('cache') WHERE name=?)",
                [column],
                |row| row.get(0),
            )?;
            if !present {
                tx.execute_batch(&format!("ALTER TABLE cache ADD COLUMN {column} INTEGER"))?;
            }
        }
        // Legacy Edge renewed expiry by one week on every hit. Preserve the
        // inferred access time so an upgrade does not restart the idle timer.
        tx.execute(
            "UPDATE cache SET last_access = min(?, max(0, expires - ?)) WHERE last_access IS NULL",
            params![now_ms(), WEEK_MS],
        )?;
        tx.execute_batch("CREATE INDEX IF NOT EXISTS cache_last_access ON cache(last_access)")?;
        tx.commit()?;
        // Image workers can open the store before the Flutter settings page or
        // maintenance service. Use the saved policy even for this first prune.
        let settings = crate::settings::load_global_settings(data_path)?;
        let retention = settings["cacheRetentionDays"].as_u64().unwrap_or(7);
        let mut cache = Self {
            db,
            root,
            bucket: 0,
            size: 0,
            limit: settings["cacheSize"]
                .as_u64()
                .unwrap_or(2048)
                .saturating_mul(1024 * 1024),
            retention_ms: Self::retention_ms(retention)?,
            image_loads: HashMap::new(),
        };
        for (key, dir, name) in cache.entries()? {
            match cache
                .file(&dir, &name)
                .and_then(|p| Ok(fs::metadata(p)?.len()))
            {
                Ok(size) => cache.size += size,
                Err(_) => {
                    cache.db.execute("DELETE FROM cache WHERE key=?", [&key])?;
                }
            }
        }
        cache.prune()?;
        Ok(cache)
    }

    fn file(&self, dir: &str, name: &str) -> Result<PathBuf> {
        ensure!(
            !dir.is_empty() && dir.bytes().all(|c| c.is_ascii_digit()),
            "invalid cache directory"
        );
        ensure!(
            !name.is_empty() && name.bytes().all(|c| c.is_ascii_hexdigit()),
            "invalid cache filename"
        );
        Ok(self.root.join(dir).join(name))
    }

    fn entries(&self) -> Result<Vec<(String, String, String)>> {
        let mut stmt = self
            .db
            .prepare("SELECT key, dir, name FROM cache ORDER BY last_access, rowid")?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
        Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
    }

    fn retention_ms(days: u64) -> Result<Option<i64>> {
        ensure!(
            matches!(days, 0 | 1 | 3 | 7 | 30),
            "invalid cache retention"
        );
        Ok((days != 0).then_some(days as i64 * DAY_MS))
    }

    pub fn set_policy(&mut self, megabytes: u64, days: u64) -> Result<()> {
        self.retention_ms = Self::retention_ms(days)?;
        self.limit = megabytes.saturating_mul(1024 * 1024);
        self.prune()
    }

    fn expiry(&self, accessed: i64, ttl: Option<i64>) -> i64 {
        ttl.or(self.retention_ms)
            .map_or(i64::MAX, |duration| accessed.saturating_add(duration))
    }

    pub fn write(&mut self, key: &str, bytes: &[u8], ttl_ms: Option<i64>) -> Result<()> {
        self.bucket = (self.bucket + 1) % 100;
        let dir = self.bucket.to_string();
        let name = format!("{:x}", md5::compute(key.as_bytes()));
        let file = self.file(&dir, &name)?;
        fs::create_dir_all(file.parent().context("cache parent missing")?)?;
        // The previous entry remains available until the new payload is fully written.
        let temporary = file.with_extension("tmp");
        fs::write(&temporary, bytes)?;
        self.delete(key)?;
        if file.exists() {
            fs::remove_file(&file)?;
        }
        fs::rename(temporary, &file)?;
        let now = now_ms();
        if let Err(error) = self.db.execute(
            "INSERT OR REPLACE INTO cache (key,dir,name,expires,last_access,ttl_ms) VALUES (?,?,?,?,?,?)",
            params![key, dir, name, self.expiry(now, ttl_ms), now, ttl_ms],
        ) {
            let _ = fs::remove_file(file);
            return Err(error.into());
        }
        self.size += bytes.len() as u64;
        self.prune()
    }

    /// Coalesce transfers for one image until that image is explicitly refreshed.
    pub(crate) fn image_load(&mut self, key: &str) -> Arc<tokio::sync::Mutex<()>> {
        if let Some(load) = self.image_loads.get(key).and_then(Weak::upgrade) {
            return load;
        }
        self.image_loads.retain(|_, load| load.strong_count() > 0);
        let load = Arc::new(tokio::sync::Mutex::new(()));
        self.image_loads.insert(key.into(), Arc::downgrade(&load));
        load
    }

    pub(crate) fn finish_image_load(
        &mut self,
        key: &str,
        load: &Arc<tokio::sync::Mutex<()>>,
        bytes: &[u8],
    ) -> Result<()> {
        if self
            .image_loads
            .get(key)
            .is_some_and(|current| current.ptr_eq(&Arc::downgrade(load)))
        {
            self.write(key, bytes, None)?;
        }
        Ok(())
    }

    pub(crate) fn invalidate_image(&mut self, key: &str) -> Result<()> {
        self.delete(key)?;
        self.image_loads.remove(key);
        Ok(())
    }

    pub fn find(&mut self, key: &str) -> Result<Option<String>> {
        self.find_at(key, now_ms())
    }

    fn find_at(&mut self, key: &str, now: i64) -> Result<Option<String>> {
        let row: Option<(String, String, i64, Option<i64>)> = self
            .db
            .query_row(
                "SELECT dir,name,last_access,ttl_ms FROM cache WHERE key=?",
                [key],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        let Some((dir, name, accessed, ttl)) = row else {
            return Ok(None);
        };
        let file = self.file(&dir, &name)?;
        if self.expiry(accessed, ttl) <= now || !file.is_file() {
            self.delete(key)?;
            return Ok(None);
        }
        self.db.execute(
            "UPDATE cache SET last_access=?, expires=? WHERE key=?",
            params![now, self.expiry(now, ttl), key],
        )?;
        Ok(Some(file.to_string_lossy().into_owned()))
    }

    pub fn delete(&mut self, key: &str) -> Result<()> {
        let row: Option<(String, String)> = self
            .db
            .query_row("SELECT dir,name FROM cache WHERE key=?", [key], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .optional()?;
        if let Some((dir, name)) = row {
            let file = self.file(&dir, &name)?;
            match fs::metadata(&file) {
                Ok(metadata) => {
                    fs::remove_file(file)?;
                    self.size = self.size.saturating_sub(metadata.len());
                }
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
            self.db.execute("DELETE FROM cache WHERE key=?", [key])?;
        }
        Ok(())
    }

    pub fn prune(&mut self) -> Result<()> {
        self.prune_at(now_ms())
    }

    fn prune_at(&mut self, now: i64) -> Result<()> {
        let cutoff = self.retention_ms.map(|ttl| now.saturating_sub(ttl));
        let expired = {
            let mut stmt = self.db.prepare(
                "SELECT key FROM cache WHERE (ttl_ms IS NULL AND last_access <= ?)
                 OR (ttl_ms IS NOT NULL AND last_access + ttl_ms <= ?)",
            )?;
            let rows = stmt.query_map(params![cutoff, now], |r| r.get::<_, String>(0))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        for key in expired {
            self.delete(&key)?;
        }
        if self.size <= self.limit {
            return Ok(());
        }
        for (key, _, _) in self.entries()? {
            if self.size <= self.limit {
                break;
            }
            self.delete(&key)?;
        }
        Ok(())
    }

    pub fn clear(&mut self) -> Result<()> {
        // Delete only indexed files, never recursively delete a caller-supplied directory.
        for (key, _, _) in self.entries()? {
            self.delete(&key)?;
        }
        self.size = 0;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persists_replaces_expires_and_enforces_limit() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().to_str().unwrap();
        let mut cache = Cache::open(path, path)?;
        cache.write("cover", b"old", None)?;
        cache.write("cover", b"new image", None)?;
        assert_eq!(cache.size, 9);
        drop(cache);
        let mut cache = Cache::open(path, path)?;
        assert_eq!(fs::read(cache.find("cover")?.unwrap())?, b"new image");
        assert_eq!(cache.size, 9);
        cache.write("expired", b"gone", Some(-1))?;
        assert!(cache.find("expired")?.is_none());
        cache.limit = 0;
        cache.prune()?;
        assert!(cache.find("cover")?.is_none());
        assert_eq!(cache.size, 0);
        Ok(())
    }

    #[test]
    fn migrates_old_access_times_before_pruning_with_the_saved_policy() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().to_str().unwrap();
        fs::create_dir_all(dir.path().join("cache/42"))?;
        fs::write(dir.path().join("cache/42/abc123"), b"legacy")?;
        let db = Connection::open(dir.path().join("cache.db"))?;
        db.execute_batch("CREATE TABLE cache (key TEXT PRIMARY KEY NOT NULL, dir TEXT NOT NULL, name TEXT NOT NULL, expires INTEGER NOT NULL, type TEXT)")?;
        let last_access = now_ms() - 12 * DAY_MS;
        db.execute(
            "INSERT INTO cache VALUES ('legacy','42','abc123',?,NULL)",
            [last_access + WEEK_MS],
        )?;
        drop(db);
        fs::write(
            dir.path().join("appdata.json"),
            r#"{"settings":{"cacheRetentionDays":0,"cacheSize":3072}}"#,
        )?;
        let mut cache = Cache::open(path, path)?;
        assert_eq!(cache.limit, 3072 * 1024 * 1024);
        assert_eq!(
            cache
                .db
                .query_row("SELECT last_access FROM cache", [], |r| r.get::<_, i64>(0))?,
            last_access
        );
        assert_eq!(cache.size, 6);
        // Changing to three days immediately evicts the untouched legacy row.
        cache.set_policy(3072, 3)?;
        assert!(cache.find("legacy")?.is_none());
        assert!(!dir.path().join("cache/42/abc123").exists());
        Ok(())
    }

    #[test]
    fn idle_access_renews_and_never_still_evicts_least_recently_used_images() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().to_str().unwrap();
        let downloaded = dir.path().join("downloaded/book/page");
        fs::create_dir_all(downloaded.parent().unwrap())?;
        fs::write(&downloaded, b"offline")?;
        let mut cache = Cache::open(path, path)?;
        cache.write("old", b"old", None)?;
        cache.write("read", b"book", None)?;
        let start: i64 = cache.db.query_row(
            "SELECT last_access FROM cache WHERE key='read'",
            [],
            |row| row.get(0),
        )?;
        cache.set_policy(1, 1)?;
        assert!(cache.find_at("read", start + DAY_MS - 1)?.is_some());
        cache.prune_at(start + DAY_MS)?;
        assert_eq!(cache.size, 4);
        assert!(cache.find_at("old", start + DAY_MS)?.is_none());
        cache.set_policy(1, 0)?;
        cache.prune_at(start + 100 * DAY_MS)?;
        assert!(cache.find_at("read", start + 100 * DAY_MS)?.is_some());
        // A new image written in the simulated interval is less recently read.
        cache.write("unread", &vec![0; 1024 * 1024], None)?;
        assert!(cache.find("unread")?.is_none());
        assert_eq!(cache.size, 4);
        cache.write("short", b"short ttl", Some(1000))?;
        assert!(cache.find_at("short", now_ms() + 1500)?.is_none());
        cache.set_policy(0, 0)?;
        assert_eq!(cache.size, 0);
        assert_eq!(fs::read(downloaded)?, b"offline");
        Ok(())
    }
}
