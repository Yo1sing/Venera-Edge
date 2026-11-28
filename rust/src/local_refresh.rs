use super::*;
use std::collections::{HashMap, HashSet};

#[derive(Default, Serialize)]
pub(super) struct Summary {
    discovered: usize,
    updated: usize,
    missing: usize,
}

#[derive(Default)]
struct Metadata {
    title: Option<String>,
    author: Option<String>,
    description: Option<String>,
    tags: Option<Vec<String>>,
}

fn tags(text: &str) -> Vec<String> {
    text.split([',', ';', '|'])
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .take(256)
        .map(str::to_owned)
        .collect()
}

fn json_metadata(bytes: &[u8]) -> Option<Metadata> {
    let value: Value = serde_json::from_slice(bytes).ok()?;
    let object = value.as_object()?;
    let text = |key: &str| {
        object
            .get(key)?
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    };
    Some(Metadata {
        title: text("title").or_else(|| text("Title")),
        author: text("author").or_else(|| text("Author")),
        description: text("description").or_else(|| text("summary")),
        tags: match object.get("tags") {
            Some(Value::String(s)) => Some(tags(s)),
            Some(Value::Array(list)) if list.len() <= 256 => list
                .iter()
                .map(|s| s.as_str().filter(|s| s.len() <= 1024).map(str::to_owned))
                .collect(),
            _ => None,
        },
    })
}

fn xml_metadata(bytes: &[u8]) -> Option<Metadata> {
    let document = roxmltree::Document::parse(std::str::from_utf8(bytes).ok()?).ok()?;
    let text = |tag: &str| {
        let text = document
            .descendants()
            .filter(|n| n.has_tag_name(tag))
            .filter_map(|n| n.text())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(", ");
        (!text.is_empty()).then_some(text)
    };
    Some(Metadata {
        title: text("Title"),
        author: text("Writer").or_else(|| text("Penciller")),
        description: text("Summary"),
        tags: text("Genre").map(|s| tags(&s)),
    })
}

async fn metadata(files: &Files, entries: &[Entry]) -> Result<Metadata> {
    const LIMIT: u64 = 1024 * 1024;
    for filename in ["metadata.json", "ComicInfo.xml"] {
        let Some(path) = entries
            .iter()
            .find(|e| !e.is_dir && name(&e.path).eq_ignore_ascii_case(filename))
            .map(|e| &e.path)
        else {
            continue;
        };
        let bytes = if saf(path) {
            let value = files.refresh_request("readMetadata", path).await?;
            if value.is_null() {
                continue;
            }
            crate::script_crypto::bytes(&value)?
        } else {
            let mut bytes = Vec::new();
            std::fs::File::open(path)?
                .take(LIMIT + 1)
                .read_to_end(&mut bytes)?;
            bytes
        };
        if bytes.len() as u64 <= LIMIT {
            let metadata = if filename == "metadata.json" {
                json_metadata(&bytes)
            } else {
                xml_metadata(&bytes)
            };
            if let Some(metadata) = metadata {
                return Ok(metadata);
            }
        }
    }
    Ok(Metadata::default())
}

fn path_key(path: &str) -> String {
    if saf(path) {
        path.trim_end_matches('/').into()
    } else if cfg!(windows) {
        path.trim_end_matches(['/', '\\'])
            .replace('\\', "/")
            .to_lowercase()
    } else {
        path.trim_end_matches('/').into()
    }
}

/// Retain source IDs (including groups) so progress stays attached to the same chapter.
fn sync_chapters(comic: &mut LocalComic, directories: &[String]) {
    let mut chapters = comic.chapters.as_object().cloned().unwrap_or_default();
    let grouped = !chapters.is_empty() && chapters.values().all(Value::is_object);
    let mut matched = HashSet::new();
    let mut downloaded = Vec::new();
    let disk: HashSet<&str> = directories.iter().map(String::as_str).collect();
    let mut match_chapter = |id: &String, _: &mut Value| {
        let sanitized = crate::api::local::chapter_directory_name(id.clone());
        let folder = disk.get(sanitized.as_str()).or_else(|| {
            if comic.comic_type == 0 {
                disk.get(id.as_str())
            } else {
                None
            }
        });
        if let Some(folder) = folder {
            matched.insert(*folder);
            downloaded.push(id.clone());
        }
        folder.is_some() || comic.comic_type != 0
    };
    if grouped {
        for group in chapters.values_mut().filter_map(Value::as_object_mut) {
            group.retain(&mut match_chapter);
        }
    } else {
        chapters.retain(&mut match_chapter);
    }
    for folder in directories
        .iter()
        .filter(|dir| !matched.contains(dir.as_str()))
    {
        if comic.comic_type != 0 && !comic.chapters.is_null() {
            // A source only knows how to open IDs from its own chapter index.
            continue;
        }
        if grouped {
            chapters
                .values_mut()
                .last()
                .and_then(Value::as_object_mut)
                .unwrap()
                .insert(folder.clone(), Value::String(folder.clone()));
        } else {
            chapters.insert(folder.clone(), Value::String(folder.clone()));
        }
        downloaded.push(folder.clone());
    }
    comic.chapters = if chapters.is_empty() {
        Value::Null
    } else {
        Value::Object(chapters)
    };
    comic.downloaded_chapters = downloaded;
}

/// An empty directory or a cover alone does not contain a readable book.
async fn inspect(
    files: &Files,
    path: &str,
    old: Option<&LocalComic>,
) -> Result<Option<LocalComic>> {
    let mut entries = files.list_entries(path, true).await?;
    entries.sort_by(|a, b| a.path.cmp(&b.path));
    let is_page = |e: &Entry| {
        !e.is_dir
            && is_image(&e.path)
            && !name(&e.path).starts_with('.')
            && !name(&e.path).to_ascii_lowercase().starts_with("cover.")
    };
    let root_page = entries.iter().find(|e| is_page(e));
    let mut folders = Vec::new();
    let mut chapter_cover = None;
    for entry in entries
        .iter()
        .filter(|e| e.is_dir && !name(&e.path).starts_with('.'))
    {
        let children = files.list_entries(&entry.path, true).await?;
        if let Some(first) = children
            .iter()
            .filter(|e| is_page(e))
            .min_by_key(|e| &e.path)
        {
            let folder = name(&entry.path);
            folders.push(folder.to_owned());
            chapter_cover.get_or_insert_with(|| format!("{folder}/{}", name(&first.path)));
        }
    }
    if root_page.is_none() && folders.is_empty() {
        return Ok(None);
    }
    let cover = entries
        .iter()
        .find(|e| {
            !e.is_dir
                && is_image(&e.path)
                && name(&e.path).to_ascii_lowercase().starts_with("cover.")
        })
        .or(root_page)
        .map(|e| name(&e.path).to_owned())
        .or(chapter_cover)
        .context("Missing cover")?;
    let metadata = metadata(files, &entries).await?;
    let mut comic = match old {
        Some(old) => old.clone(),
        None => LocalComic {
            is_missing: false,
            id: String::new(),
            title: name(path).into(),
            subtitle: String::new(),
            description: String::new(),
            tags: vec![],
            directory: name(path).into(),
            chapters: Value::Null,
            cover: String::new(),
            comic_type: 0,
            downloaded_chapters: vec![],
            created_at: files
                .modified(path)
                .await
                .unwrap_or_else(|_| crate::cache::now_ms()),
        },
    };
    if let Some(title) = metadata.title {
        comic.title = title;
    }
    if let Some(author) = metadata.author {
        comic.subtitle = author;
    }
    if let Some(description) = metadata.description {
        comic.description = description;
    }
    if let Some(tags) = metadata.tags {
        comic.tags = tags;
    }
    comic.cover = cover;
    sync_chapters(&mut comic, &folders);
    comic.is_missing = !comic.chapters.is_null() && comic.downloaded_chapters.is_empty();
    Ok(Some(comic))
}

async fn is_directory(files: &Files, path: &str) -> Result<bool> {
    if saf(path) {
        return files
            .refresh_request("isDirectoryForRefresh", path)
            .await?
            .as_bool()
            .context("Invalid directory receipt");
    }
    match std::fs::symlink_metadata(path) {
        Ok(metadata) => Ok(metadata.is_dir()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.into()),
    }
}

pub(super) async fn run(worker: &Worker, files: &Files, db: &Database) -> Result<Summary> {
    let options = &db.options;
    let _publish = tokio::select! {
        _ = worker.cancel.cancelled() => anyhow::bail!("Local operation cancelled"),
        guard = refresh_lock(&options.data_path) => guard,
    };
    let root = &options.local_path;
    crate::local_storage::check_refresh_root(&options.data_path, root)?;
    ensure!(
        is_directory(files, root).await?,
        "Library directory unavailable: {root}"
    );
    let library = LocalLibrary::open(&join(&options.data_path, "local.db"))?;
    let mut known = HashMap::<String, Vec<LocalComic>>::new();
    for comic in library.list("time_desc", None, None)? {
        known
            .entry(path_key(&resolve(root, &comic.directory)?))
            .or_default()
            .push(comic);
    }
    let mut new = Vec::new();
    let mut changes = Vec::new();
    let mut summary = Summary::default();
    let mut scan_paths = Vec::new();
    for entry in files.list_entries(root, true).await? {
        if entry.is_dir && !name(&entry.path).starts_with('.') {
            let books = known.remove(&path_key(&entry.path)).unwrap_or_default();
            scan_paths.push((entry.path, books, true));
        }
    }
    for books in known.into_values() {
        let path = resolve(root, &books[0].directory)?;
        let exists = is_directory(files, &path).await?;
        if !exists && saf(&path) && crate::local_storage::member(root, &path).is_none() {
            let parent = path.rsplit_once('/').map(|(p, _)| p).unwrap_or_default();
            ensure!(
                saf(parent) && is_directory(files, parent).await?,
                "Linked library directory unavailable: {path}"
            );
        }
        scan_paths.push((path, books, exists));
    }
    scan_paths.sort_by(|a, b| a.0.cmp(&b.0));
    for (path, books, exists) in scan_paths {
        files.check()?;
        let _ = worker
            .sender
            .try_send(json!({"kind":"progress","path":path}).to_string());
        if books.is_empty() {
            if let Some(comic) = inspect(files, &path, None).await? {
                new.push((comic, identity(&path)?));
            }
            continue;
        }
        for old in books {
            let scanned = if exists {
                inspect(files, &path, Some(&old)).await?
            } else {
                None
            };
            let mut comic = scanned.unwrap_or_else(|| {
                let mut missing = old.clone();
                missing.is_missing = true;
                missing
            });
            if comic.is_missing {
                comic.downloaded_chapters.clear();
            }
            if old != comic {
                changes.push((old, comic));
            }
        }
    }
    ensure!(
        is_directory(files, root).await?,
        "Library directory unavailable: {root}"
    );
    files.check()?;
    let connection = &db.favorites.db;
    let transaction =
        rusqlite::Transaction::new_unchecked(connection, TransactionBehavior::Immediate)?;
    for (old, mut comic) in changes {
        files.check()?;
        // A synchronous store API may have edited or removed this record during the scan.
        let current = transaction.query_row(
            "SELECT c.*, m.id IS NOT NULL AS is_missing FROM local_library.comics c
             LEFT JOIN local_library.local_missing m USING(id,comic_type) WHERE c.id=? AND c.comic_type=?",
            params![old.id, old.comic_type], crate::local::row
        ).optional()?;
        if current.as_ref() != Some(&old) {
            continue;
        }
        if comic.title != old.title
            && connection.query_row(
                "SELECT EXISTS(SELECT 1 FROM local_library.comics WHERE title=?)",
                [&comic.title],
                |r| r.get::<_, bool>(0),
            )?
        {
            comic.title = old.title.clone();
        }
        if old == comic {
            continue;
        }
        crate::local::write_row(connection, "local_library.comics", &comic)?;
        if comic.is_missing {
            connection.execute(
                "INSERT OR IGNORE INTO local_library.local_missing VALUES(?,?)",
                params![comic.id, comic.comic_type],
            )?;
        } else {
            connection.execute(
                "DELETE FROM local_library.local_missing WHERE id=? AND comic_type=?",
                params![comic.id, comic.comic_type],
            )?;
            summary.updated += 1;
        }
    }
    for (mut comic, origin) in new {
        files.check()?;
        if transaction.query_row(
            "SELECT EXISTS(SELECT 1 FROM local_library.comics WHERE directory=?)",
            [&comic.directory],
            |r| r.get::<_, bool>(0),
        )? {
            continue;
        }
        db.insert_new(&mut comic, &origin)?;
        summary.discovered += 1;
    }
    summary.missing = transaction.query_row(
        "SELECT COUNT(*) FROM local_library.local_missing",
        [],
        |r| r.get(0),
    )?;
    files.check()?;
    transaction.commit()?;
    Ok(summary)
}
