use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::{fs, path::Path};
const DATABASES: &[&str] = &[
    "history.db",
    "local_favorite.db",
    "cookie.db",
    "read_later.db",
    "reading_statistics.db",
];

pub fn export(directory: &str, cache: &str, sync: bool) -> Result<String> {
    export_with_data(directory, cache, sync, None)
}

pub fn export_with_data(
    directory: &str,
    cache: &str,
    sync: bool,
    data: Option<&Value>,
) -> Result<String> {
    fs::create_dir_all(cache)?;
    let staging = tempfile::tempdir_in(cache)?;
    let source = Path::new(directory);
    for name in DATABASES {
        let path = source.join(name);
        if path.exists() {
            let db = rusqlite::Connection::open_with_flags(
                path,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            )?;
            db.busy_timeout(std::time::Duration::from_secs(10))?;
            db.execute(
                "VACUUM main INTO ?1",
                [staging.path().join(name).to_string_lossy().as_ref()],
            )?;
        }
    }
    let output = Path::new(cache).join(format!("{}.venera", uuid::Uuid::new_v4()));
    crate::archives::write_zip(&output, |zip| {
        for name in DATABASES {
            let path = staging.path().join(name);
            if path.exists() {
                crate::archives::add_file(zip, name, &path)?;
            }
        }
        let settings_path = if let Some(data) = data {
            let path = staging.path().join("appdata.json");
            fs::write(&path, serde_json::to_vec(data)?)?;
            path
        } else {
            source.join(if sync {
                "syncdata.json"
            } else {
                "appdata.json"
            })
        };
        crate::archives::add_file(zip, "appdata.json", &settings_path)?;
        let sources = source.join("comic_source");
        if sources.exists() {
            for entry in fs::read_dir(sources)? {
                let entry = entry?;
                if entry.file_type()?.is_file() {
                    crate::archives::add_file(
                        zip,
                        &format!("comic_source/{}", entry.file_name().to_string_lossy()),
                        &entry.path(),
                    )?;
                }
            }
        }
        Ok(())
    })?;
    Ok(output.to_string_lossy().into_owned())
}

// A version read on the same SQLite connection detects commits in WAL and
// rollback-journal mode. Close these monitors before the Windows file swap.
pub struct LocalState {
    files: std::collections::BTreeMap<std::path::PathBuf, [u8; 32]>,
    databases: Vec<(String, Option<(rusqlite::Connection, i64)>)>,
    revision: Option<i64>,
}

impl LocalState {
    pub fn capture(directory: &str) -> Result<Self> {
        crate::backup_storage::exclusive(|| {
            let root = Path::new(directory);
            let databases = DATABASES
                .iter()
                .map(|name| {
                    let path = root.join(name);
                    let version = if path.exists() {
                        let db = rusqlite::Connection::open_with_flags(
                            path,
                            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
                        )?;
                        db.busy_timeout(std::time::Duration::from_secs(10))?;
                        let version = db.query_row("PRAGMA data_version", [], |row| row.get(0))?;
                        Some((db, version))
                    } else {
                        None
                    };
                    Ok(((*name).to_owned(), version))
                })
                .collect::<Result<_>>()?;
            Ok(Self {
                files: local_files(root, |_| true)?,
                databases,
                revision: crate::settings::load(directory)?["settings"]["dataVersion"].as_i64(),
            })
        })
    }

    pub fn revision(&self) -> Option<i64> {
        self.revision
    }

    fn unchanged(&self, root: &Path) -> Result<bool> {
        if local_files(root, |_| true)? != self.files {
            return Ok(false);
        }
        for (name, version) in &self.databases {
            let current = match version {
                Some((db, _)) => {
                    Some(db.query_row("PRAGMA data_version", [], |row| row.get::<_, i64>(0))?)
                }
                None => {
                    if root.join(name).exists() {
                        return Ok(false);
                    }
                    None
                }
            };
            if current != version.as_ref().map(|(_, version)| *version) {
                return Ok(false);
            }
        }
        Ok(true)
    }
}

fn local_files(
    root: &Path,
    include: impl Fn(&Path) -> bool,
) -> Result<std::collections::BTreeMap<std::path::PathBuf, [u8; 32]>> {
    use sha2::{Digest, Sha256};
    let mut files = std::collections::BTreeMap::new();
    let mut paths = vec![root.join("appdata.json")];
    match fs::read_dir(root.join("comic_source")) {
        Ok(entries) => {
            for entry in entries {
                let entry = entry?;
                if entry.file_type()?.is_file() {
                    paths.push(entry.path());
                }
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }
    for path in paths.into_iter().filter(|p| include(p)) {
        match fs::read(&path) {
            Ok(bytes) => {
                files.insert(
                    path.strip_prefix(root)?.to_owned(),
                    Sha256::digest(bytes).into(),
                );
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.into()),
        }
    }
    Ok(files)
}

pub struct Prepared {
    pub staging: tempfile::TempDir,
    pub data: Option<Value>,
}
pub fn prepare(input: &str, cache: &str, current_version: Option<i64>) -> Result<Option<Prepared>> {
    fs::create_dir_all(cache)?;
    let staging = tempfile::tempdir_in(cache)?;
    crate::archives::extract(Path::new(input), staging.path())?;
    let data = if staging.path().join("appdata.json").exists() {
        let data: Value = serde_json::from_slice(&fs::read(staging.path().join("appdata.json"))?)?;
        ensure!(
            data["settings"].is_object() && data["searchHistory"].is_array(),
            "Invalid backup settings"
        );
        if current_version
            .zip(data["settings"]["dataVersion"].as_i64())
            .is_some_and(|(current, incoming)| incoming <= current)
        {
            return Ok(None);
        }
        Some(data)
    } else {
        None
    };
    for name in DATABASES {
        let path = staging.path().join(name);
        if path.exists() {
            let db = rusqlite::Connection::open_with_flags(
                &path,
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            )?;
            let check: String = db.query_row("PRAGMA quick_check", [], |r| r.get(0))?;
            ensure!(check == "ok", "Corrupt database in backup: {name}");
            match *name {
                "read_later.db" => {
                    drop(db);
                    crate::read_later::validate_backup(&path)?;
                }
                "reading_statistics.db" => crate::api::reading_statistics::validate_backup(&db)?,
                _ => {}
            }
        }
    }
    ensure!(
        data.is_some() || DATABASES.iter().any(|n| staging.path().join(n).exists()),
        "Empty or invalid backup"
    );
    Ok(Some(Prepared { staging, data }))
}
fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    if from.is_dir() {
        fs::create_dir_all(to)?;
        for entry in fs::read_dir(from)? {
            let entry = entry?;
            ensure!(!entry.file_type()?.is_symlink(), "Backup symlink rejected");
            copy_tree(&entry.path(), &to.join(entry.file_name()))?;
        }
    } else {
        fs::copy(from, to)?;
    }
    Ok(())
}
impl Prepared {
    pub fn apply_checked(&self, directory: &str, local: Option<LocalState>) -> Result<String> {
        let root = Path::new(directory);
        fs::create_dir_all(root)?;
        let staging = tempfile::tempdir_in(root)?;
        let rollback = tempfile::tempdir_in(root)?;
        let mut names = Vec::new();
        for name in DATABASES
            .iter()
            .copied()
            .chain(std::iter::once("comic_source"))
        {
            let source = self.staging.path().join(name);
            if source.exists() {
                copy_tree(&source, &staging.path().join(name))?;
                names.push(name.to_owned());
            }
        }
        crate::backup_storage::exclusive(|| {
            if let Some(local) = local {
                ensure!(
                    local.unchanged(root)?,
                    "Local data changed while the backup was being prepared; the backup was not applied"
                );
            }
            let mut current = crate::settings::load(directory)?;
            let source_script = |p: &Path| p.extension().is_some_and(|ext| ext == "js");
            let changed_scripts = names.iter().any(|name| name == "comic_source")
                && current["settings"]["comicSourceProvenance"]
                    .as_object()
                    .is_some_and(|m| !m.is_empty())
                && local_files(root, source_script)? != local_files(staging.path(), source_script)?;
            if changed_scripts {
                // The archived scripts replace the whole directory. A catalog
                // filename can differ from the local filename, so old bindings
                // cannot identify which replacement script they apply to.
                // merge() below restores only provenance accepted from this archive.
                current["settings"]["comicSourceProvenance"] = json!({});
            }
            if let Some(data) = &self.data {
                let revision = current["settings"]["dataVersion"].as_u64().unwrap_or(0);
                current = crate::settings::merge(current, data.clone())?;
                if current["settings"]["dataVersion"].as_u64().unwrap_or(0) < revision {
                    current["settings"]["dataVersion"] = revision.into();
                }
            }
            if self.data.is_some() || changed_scripts {
                crate::settings::save(
                    staging.path().to_str().context("Invalid backup path")?,
                    current.clone(),
                )?;
                names.extend(["appdata.json".into(), "syncdata.json".into()]);
            }
            crate::backup_storage::disconnect(root)?;
            let mut installed = Vec::new();
            let mut saved = Vec::new();
            let result = (|| -> Result<()> {
                // Include SQLite sidecars in rollback after all live handles are disconnected.
                for name in &names {
                    for candidate in std::iter::once(name.clone()).chain(if name.ends_with(".db") {
                        vec![
                            format!("{name}-wal"),
                            format!("{name}-shm"),
                            format!("{name}-journal"),
                        ]
                    } else {
                        vec![]
                    }) {
                        if root.join(&candidate).exists() {
                            fs::rename(root.join(&candidate), rollback.path().join(&candidate))?;
                            saved.push(candidate);
                        }
                    }
                    fs::rename(staging.path().join(name), root.join(name))?;
                    installed.push(name.clone());
                }
                Ok(())
            })();
            if let Err(error) = result {
                let recovery = (|| -> Result<()> {
                    for name in installed.iter().rev() {
                        let path = root.join(name);
                        if path.is_dir() {
                            fs::remove_dir_all(path)?;
                        } else {
                            fs::remove_file(path)?;
                        }
                    }
                    for name in saved.iter().rev() {
                        fs::rename(rollback.path().join(name), root.join(name))?;
                    }
                    Ok(())
                })();
                if let Err(recovery_error) = recovery {
                    let retained = rollback.keep();
                    anyhow::bail!("Restore failed: {error:#}; rollback failed: {recovery_error:#}. Original files retained at {}",retained.display());
                }
                return Err(error);
            }
            Ok(
                json!({"data":current,"sourcesChanged":names.iter().any(|n|n=="comic_source")})
                    .to_string(),
            )
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restored_scripts_only_use_provenance_from_the_same_archive() -> Result<()> {
        let cache = tempfile::tempdir()?;
        let local = tempfile::tempdir()?;
        let local_dir = local.path().to_str().unwrap();
        let local_script = local.path().join("comic_source/installed.js");
        fs::create_dir(local.path().join("comic_source"))?;
        let database = cache.path().join("history.db");
        rusqlite::Connection::open(&database)?
            .execute_batch("CREATE TABLE fixture (id INTEGER)")?;
        let snapshot = |origin: &str| {
            json!({
                "settings": {
                    "comicSourceLibraries": [
                        {"id":"old","url":"https://old.example/catalog"},
                        {"id":"new","url":"https://new.example/catalog"}
                    ],
                    "comicSourceProvenance": {"comic":{"originId":origin,"updateLibraryId":origin,
                        "libraryIds":[origin],"sourceFileName":"remote.js"}}
                }, "searchHistory":[]
            })
        };
        let restore =
            |metadata: Option<Value>, script: Option<&str>, exclusions: &str| -> Result<Value> {
                let mut baseline = snapshot("old");
                baseline["settings"]["disableSyncFields"] = json!(exclusions);
                crate::settings::save(local_dir, baseline)?;
                fs::write(&local_script, "original")?;
                let path = cache.path().join("restore.venera");
                crate::archives::write_zip(&path, |zip| {
                    if let Some(data) = metadata {
                        crate::archives::add_bytes(
                            zip,
                            "appdata.json",
                            &serde_json::to_vec(&data)?,
                            false,
                        )?;
                    }
                    if let Some(code) = script {
                        crate::archives::add_bytes(
                            zip,
                            "comic_source/installed.js",
                            code.as_bytes(),
                            false,
                        )?;
                    }
                    crate::archives::add_file(zip, "history.db", &database)
                })?;
                prepare(path.to_str().unwrap(), cache.path().to_str().unwrap(), None)?
                    .unwrap()
                    .apply_checked(local_dir, None)?;
                assert_eq!(
                    fs::read_to_string(&local_script)?,
                    script.unwrap_or("original")
                );
                Ok(
                    crate::settings::load(local_dir)?["settings"]["comicSourceProvenance"]["comic"]
                        ["originId"]
                        .clone(),
                )
            };
        let legacy = json!({"settings":{},"searchHistory":[]});
        assert_eq!(restore(Some(legacy.clone()), None, "")?, "old");
        assert_eq!(restore(Some(legacy.clone()), Some("original"), "")?, "old");
        assert_eq!(restore(Some(legacy), Some("replacement"), "")?, Value::Null);
        assert_eq!(restore(None, Some("replacement"), "")?, Value::Null);
        assert_eq!(
            restore(Some(snapshot("new")), Some("replacement"), "")?,
            "new"
        );
        assert_eq!(
            restore(
                Some(snapshot("new")),
                Some("replacement"),
                "comicSourceLibraries"
            )?,
            Value::Null
        );
        let mut sender_excluded = snapshot("new");
        sender_excluded["settings"]["disableSyncFields"] = json!("comicSourceProvenance");
        assert_eq!(
            restore(
                Some(crate::settings::sync_snapshot(sender_excluded)),
                Some("replacement"),
                ""
            )?,
            Value::Null
        );
        Ok(())
    }

    #[test]
    fn sync_archive_preserves_local_flash_overrides_when_either_device_opts_out() -> Result<()> {
        let source = tempfile::tempdir()?;
        let target = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let (source, target, cache) = (
            source.path().to_str().unwrap(),
            target.path().to_str().unwrap(),
            cache.path().to_str().unwrap(),
        );
        let flash = "flashWhiteScreenOnPageTurn";
        for sender_sync in [true, false] {
            crate::settings::save(
                source,
                json!({
                    "settings": {
                        "deviceId": "sender", "readerOrientationBehavior": "rememberPerComic",
                        "disableSyncFields": if sender_sync { "" } else { flash }, flash: true,
                        "comicSpecificSettings": {"book": {"enabled": true, flash: true, "readerNightMode": "red"}},
                        "deviceSpecificSettings": {"sender": {"enabled": true, flash: true}}
                    }, "searchHistory": []
                }),
            )?;
            let archive = export(source, cache, true)?;
            let prepared = prepare(&archive, cache, None)?.unwrap();
            let archived = &prepared.data.as_ref().unwrap()["settings"];
            assert!(archived.get("readerOrientationBehavior").is_none());
            assert_eq!(archived.get(flash).is_some(), sender_sync);
            assert_eq!(
                archived["comicSpecificSettings"]["book"]
                    .get(flash)
                    .is_some(),
                sender_sync
            );
            assert_eq!(
                archived["deviceSpecificSettings"]["sender"]
                    .get(flash)
                    .is_some(),
                sender_sync
            );

            for receiver_sync in [true, false] {
                crate::settings::save(
                    target,
                    json!({
                        "settings": {
                            "deviceId": "receiver", "readerOrientationBehavior": "sessionOnly",
                            "disableSyncFields": if receiver_sync { "" } else { flash }, flash: false,
                            "comicSpecificSettings": {"book": {"enabled": true, flash: false}},
                            "deviceSpecificSettings": {"receiver": {"enabled": true, flash: true}}
                        }, "searchHistory": []
                    }),
                )?;
                prepared.apply_checked(target, None)?;
                let saved = &crate::settings::load(target)?["settings"];
                let sync_flash = sender_sync && receiver_sync;
                assert_eq!(saved[flash], sync_flash);
                assert_eq!(saved["comicSpecificSettings"]["book"][flash], sync_flash);
                assert_eq!(
                    saved["comicSpecificSettings"]["book"]["readerNightMode"],
                    "red"
                );
                assert_eq!(
                    saved["deviceSpecificSettings"]["sender"]
                        .get(flash)
                        .is_some(),
                    sync_flash
                );
                if !sync_flash {
                    assert_eq!(crate::settings::reader_setting(saved, None, flash), true);
                }
                assert_eq!(saved["readerOrientationBehavior"], "sessionOnly");
            }
        }
        Ok(())
    }

    #[test]
    fn optional_reading_databases_restore_on_open_handles() -> Result<()> {
        use crate::api::read_later::{ReadLaterEntry, ReadLaterStore};
        use crate::api::reading_statistics::{ReadingDaySlice, ReadingStatisticsStore};

        let root = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let directory = root.path().to_str().unwrap();
        let cache = cache.path().to_str().unwrap();
        crate::settings::save(directory, json!({"settings":{},"searchHistory":[]}))?;
        let old_backup = export(directory, cache, false)?;
        let queue = ReadLaterStore::open(root.path().join("read_later.db").display().to_string())?;
        let stats = ReadingStatisticsStore::open(
            root.path()
                .join("reading_statistics.db")
                .display()
                .to_string(),
        )?;
        let entry = ReadLaterEntry {
            id: "shared".into(),
            comic_type: 7,
            source_key: "source".into(),
            title: "待读".into(),
            subtitle: String::new(),
            description: String::new(),
            tags: vec!["tag".into()],
            cover: "cover.jpg".into(),
            added_at: 100,
        };
        queue.add(vec![entry.clone()])?;
        stats.record(
            entry.id.clone(),
            entry.comic_type,
            entry.title.clone(),
            String::new(),
            entry.cover.clone(),
            vec![ReadingDaySlice {
                day: "2026-11-28".into(),
                seconds: 52,
                end_ms: 100_000,
            }],
        )?;
        let summary = || stats.summary("2026-11-22".into(), "2026-11-28".into());
        let before = summary()?;
        assert_eq!(serde_json::from_str::<Value>(&before)?["total"], 52);

        // A settings-only backup predates both stores and keeps local records.
        prepare(&old_backup, cache, None)?
            .unwrap()
            .apply_checked(directory, None)?;
        assert_eq!(queue.list(String::new())?, vec![entry.clone()]);
        assert_eq!(summary()?, before);
        let backup = export(directory, cache, true)?;
        queue.clear()?;
        stats.clear()?;
        prepare(&backup, cache, None)?
            .unwrap()
            .apply_checked(directory, None)?;
        assert_eq!(queue.list(String::new())?, vec![entry]);
        assert_eq!(summary()?, before);
        Ok(())
    }

    #[test]
    fn rejects_live_sqlite_edits_and_reopens_existing_handles() -> Result<()> {
        let root = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let path = root.path().to_str().unwrap();
        crate::settings::save(
            path,
            json!({"settings":{"dataVersion":2},"searchHistory":[]}),
        )?;
        let cookies = crate::api::cookies::CookieStore::open(
            root.path().join("cookie.db").to_string_lossy().into_owned(),
        )?;
        let url = "https://example.test/".to_owned();
        cookies.save_headers(url.clone(), vec!["session=from-backup".into()])?;
        let backup = export(path, cache.path().to_str().unwrap(), false)?;
        let local = LocalState::capture(path)?;
        cookies.save_headers(url.clone(), vec!["session=local-edit".into()])?;
        let prepared = prepare(&backup, cache.path().to_str().unwrap(), None)?.unwrap();
        let error = prepared.apply_checked(path, Some(local)).unwrap_err();
        assert!(error.to_string().contains("Local data changed"));
        assert_eq!(cookies.header(url.clone())?, "session=local-edit");

        let old_generation = cookies.generation()?;
        prepared.apply_checked(path, None)?;
        assert_ne!(cookies.generation()?, old_generation);
        cookies.save_response(
            &url,
            vec!["session=stale-response".into()],
            None,
            old_generation,
        )?;
        assert_eq!(cookies.header(url)?, "session=from-backup");
        Ok(())
    }

    #[cfg(windows)]
    #[test]
    fn restore_rolls_back_database_when_settings_file_cannot_be_replaced() -> Result<()> {
        use std::os::windows::fs::OpenOptionsExt;
        let root = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let path = root.path().to_str().unwrap();
        crate::settings::save(
            path,
            json!({"settings":{"dataVersion":2},"searchHistory":["backup"]}),
        )?;
        let cookies = crate::api::cookies::CookieStore::open(
            root.path().join("cookie.db").to_string_lossy().into_owned(),
        )?;
        let url = "https://example.test/".to_owned();
        cookies.save_headers(url.clone(), vec!["session=from-backup".into()])?;
        let backup = export(path, cache.path().to_str().unwrap(), false)?;
        cookies.save_headers(url.clone(), vec!["session=local-edit".into()])?;
        crate::settings::save(
            path,
            json!({"settings":{"dataVersion":3},"searchHistory":["local"]}),
        )?;
        let _lock = fs::OpenOptions::new()
            .read(true)
            .share_mode(0x1 | 0x2) // Permit reading/writing the live file, but deny replacing it.
            .open(root.path().join("appdata.json"))?;
        let prepared = prepare(&backup, cache.path().to_str().unwrap(), None)?.unwrap();
        assert!(prepared.apply_checked(path, None).is_err());
        assert_eq!(cookies.header(url)?, "session=local-edit");
        assert_eq!(
            crate::settings::load(path)?["searchHistory"],
            json!(["local"])
        );
        Ok(())
    }

    #[test]
    fn backup_snapshots_live_sqlite_and_restores_settings() -> Result<()> {
        let root = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let path = root.path().to_str().unwrap();
        let db = rusqlite::Connection::open(root.path().join("history.db"))?;
        db.execute_batch("PRAGMA journal_mode=WAL;CREATE TABLE test(value TEXT);INSERT INTO test VALUES ('原始');")?;
        crate::settings::save(
            path,
            json!({"settings":{"dataVersion":2,"proxy":"local"},"searchHistory":["漫画"]}),
        )?;
        let backup = export(path, cache.path().to_str().unwrap(), false)?;
        db.execute("UPDATE test SET value='changed'", [])?;
        drop(db);
        let prepared = prepare(&backup, cache.path().to_str().unwrap(), Some(1))?.unwrap();
        prepared.apply_checked(path, None)?;
        let db = rusqlite::Connection::open(root.path().join("history.db"))?;
        assert_eq!(
            db.query_row("SELECT value FROM test", [], |r| r.get::<_, String>(0))?,
            "原始"
        );
        assert!(prepare(&backup, cache.path().to_str().unwrap(), Some(2))?.is_none());
        Ok(())
    }
}
