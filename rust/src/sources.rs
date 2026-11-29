use crate::{
    api::http::{HttpCancellation, HttpHeader, HttpUpload},
    script::Engine,
};
use anyhow::{anyhow, ensure, Context, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
mod providers;
use providers::{Offer, Plan};

#[derive(Clone, Serialize)]
pub struct Source {
    #[serde(flatten)]
    metadata: Value,
    file_path: String,
    #[serde(skip)]
    code: String,
}

impl Source {
    fn key(&self) -> &str {
        self.metadata["key"].as_str().expect("validated source key")
    }
}
#[derive(Default)]
struct State {
    sources: Vec<Source>,
    updates: BTreeMap<String, String>,
    candidates: HashMap<String, Offer>,
    check_errors: Vec<String>,
    revision: u64,
}
impl State {
    fn forget_update(&mut self, key: &str) {
        self.updates.remove(key);
        self.candidates.remove(key);
    }
}
pub struct Manager {
    engine: Arc<Engine>,
    directory: PathBuf,
    state: Arc<Mutex<State>>,
    mutations: Arc<tokio::sync::Mutex<()>>,
}
#[derive(Clone)]
pub(crate) struct Shared {
    directory: PathBuf,
    state: Arc<Mutex<State>>,
    mutations: Arc<tokio::sync::Mutex<()>>,
}

fn check_cancel(cancel: &HttpCancellation) -> Result<()> {
    ensure!(!cancel.is_cancelled(), "Source operation cancelled");
    Ok(())
}
fn evaluate(engine: &Engine, code: &str) -> Result<Value> {
    crate::script::unpack(&serde_json::from_str(&engine.evaluate(code)?)?)
}
/// Legacy URL-list checks report version hints for unbound scripts.
/// These hints are never used as provider download candidates.
fn newest_version<'a>(
    engine: &Engine,
    entries: impl Iterator<Item = &'a Value>,
) -> Result<Option<String>> {
    let mut newest: Option<String> = None;
    for entry in entries {
        let Some(version) = entry["version"].as_str() else {
            continue;
        };
        let is_newer = match &newest {
            None => true,
            Some(current) => {
                evaluate(
                    engine,
                    &format!("__sources.newer({},{})", json!(version), json!(current)),
                )? == true
            }
        };
        if is_newer {
            newest = Some(version.to_owned());
        }
    }
    Ok(newest)
}
fn atomic_write(path: &Path, code: &str) -> Result<()> {
    let mut file =
        tempfile::NamedTempFile::new_in(path.parent().context("Missing source directory")?)?;
    file.write_all(code.as_bytes())?;
    file.as_file().sync_all()?;
    file.persist(path)?;
    Ok(())
}

struct Prepared<'a> {
    engine: &'a Engine,
    metadata: Value,
}
impl Drop for Prepared<'_> {
    fn drop(&mut self) {
        let _ = self
            .engine
            .evaluate(&format!("__sources.discard({})", self.metadata["token"]));
    }
}
struct Blocked<'a> {
    engine: &'a Engine,
    key: String,
}
impl Drop for Blocked<'_> {
    fn drop(&mut self) {
        let _ = self
            .engine
            .evaluate(&format!("__sources.unblock({})", json!(self.key)));
    }
}

impl Manager {
    pub fn open(engine: Arc<Engine>) -> Result<Self> {
        let directory = Path::new(&engine.options()?.data_path).join("comic_source");
        fs::create_dir_all(&directory)?;
        let shared = {
            let mut shared = engine
                .source_management
                .lock()
                .map_err(|_| anyhow!("Source state poisoned"))?;
            shared
                .get_or_insert_with(|| Shared {
                    directory,
                    state: Arc::new(Mutex::new(State::default())),
                    mutations: Arc::new(tokio::sync::Mutex::new(())),
                })
                .clone()
        };
        Ok(Self {
            engine,
            directory: shared.directory,
            state: shared.state,
            mutations: shared.mutations,
        })
    }
    pub fn snapshot(&self) -> Result<String> {
        let settings = self.provider_settings()?;
        let state = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?;
        let mut updates = state.updates.clone();
        // Flutter compares serialized snapshots before publishing parsed sources.
        let mut libraries = BTreeMap::new();
        for (key, offer) in &state.candidates {
            if state
                .sources
                .iter()
                .any(|s| s.key() == key && offer.current(s, &settings))
            {
                libraries.insert(key, &offer.library);
            } else {
                updates.remove(key);
            }
        }
        let order: HashMap<_, _> = settings["comicSourceOrder"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .enumerate()
            .map(|(position, key)| (key, position))
            .collect();
        let mut sources: Vec<_> = state.sources.iter().collect();
        sources.sort_by_key(|source| order.get(source.key()).copied().unwrap_or(usize::MAX));
        Ok(json!({"sources":sources,"updates":updates,"revision":state.revision,
            "updateLibraries":libraries, "provenance":settings["comicSourceProvenance"], "checkErrors":state.check_errors}).to_string())
    }
    fn find(&self, key: &str) -> Result<Source> {
        self.state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .iter()
            .find(|source| source.key() == key)
            .cloned()
            .context("Comic source not found")
    }
    async fn validate(
        &self,
        code: &str,
        expected: Option<&str>,
        cancel: &HttpCancellation,
    ) -> Result<Value> {
        check_cancel(cancel)?;
        let mut options = self.engine.options()?;
        options.validation = true;
        let worker = Engine::open(options)?;
        let result = evaluate(
            &worker,
            &format!("__sources.prepare({},{})", json!(code), json!(expected)),
        );
        worker.shutdown().await;
        check_cancel(cancel)?;
        result
    }
    fn prepare<'a>(&'a self, code: &str, expected: Option<&str>) -> Result<Prepared<'a>> {
        let wire = self.engine.prepare_source(format!(
            "__venera.evaluate({})",
            json!(format!(
                "__sources.prepare({},{})",
                json!(code),
                json!(expected)
            ))
        ))?;
        let metadata = crate::script::unpack(&serde_json::from_str(&wire)?)?;
        Ok(Prepared {
            engine: &self.engine,
            metadata,
        })
    }
    async fn block(&self, key: &str, cancel: &HttpCancellation) -> Result<Blocked<'_>> {
        loop {
            check_cancel(cancel)?;
            if evaluate(&self.engine, &format!("__sources.tryBlock({})", json!(key)))? == true {
                return Ok(Blocked {
                    engine: &self.engine,
                    key: key.into(),
                });
            }
            tokio::select! {
                _=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),
                _=tokio::time::sleep(Duration::from_millis(20))=>{}
            }
        }
    }
    fn available_path(&self, name: &str) -> Result<PathBuf> {
        let name = crate::archives::safe_relative(name)?;
        ensure!(
            name.components().count() == 1,
            "Source name must be a file name"
        );
        let stem = name
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("source");
        for index in 0..10000 {
            let name = if index == 0 {
                format!("{stem}.js")
            } else {
                format!("{stem}({index}).js")
            };
            let path = self.directory.join(name);
            if !path.exists() {
                return Ok(path);
            }
        }
        Err(anyhow!("Too many source files with the same name"))
    }
    /// Validation and waiting remain cancellable. Once commit starts, finish the
    /// disk/runtime transaction and return its actual outcome.
    async fn commit(
        &self,
        code: String,
        name: &str,
        expected: Option<&str>,
        plan: Option<&Plan<'_>>,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        let metadata = self.validate(&code, expected, cancel).await?;
        let key = metadata["key"]
            .as_str()
            .context("Missing source key")?
            .to_owned();
        let _storage = tokio::select! {
            _ = cancel.cancelled() => anyhow::bail!("Source operation cancelled"),
            guard = crate::backup_storage::OPERATIONS.read() => guard,
        };
        let _mutation = tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=self.mutations.lock()=>guard};
        if let Some(plan) = plan {
            self.recheck_plan(plan)?;
            if let Some(offer) = plan.update_offer() {
                ensure!(
                    metadata["version"] == offer.version,
                    "Downloaded version differs from the checked catalog"
                );
            }
        }
        let replacing = expected.filter(|_| plan.is_none_or(|p| !p.installing()));
        let previous = if let Some(expected) = replacing {
            Some(self.find(expected)?)
        } else {
            None
        };
        if previous.is_none() {
            ensure!(
                !self
                    .state
                    .lock()
                    .map_err(|_| anyhow!("Source state poisoned"))?
                    .sources
                    .iter()
                    .any(|source| source.key() == key),
                "key({key}) already exists"
            );
            ensure!(
                evaluate(
                    &self.engine,
                    &format!(
                        "Object.prototype.hasOwnProperty.call(ComicSource.sources,{})",
                        json!(key)
                    )
                )? != true,
                "key({key}) already exists"
            );
        }
        let lock = self.engine.source_lock(&key);
        let _exclusive = tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=lock.write_owned()=>guard};
        let _blocked = self.block(&key, cancel).await?;
        let prepared = self.prepare(&code, expected)?;
        let path = match &previous {
            Some(source) => PathBuf::from(&source.file_path),
            None => self.available_path(name)?,
        };
        check_cancel(cancel)?;
        let mut activated = evaluate(
            &self.engine,
            &format!(
                "__sources.beginChange({},{})",
                json!(key),
                prepared.metadata["token"]
            ),
        )?;
        let commit = || atomic_write(&path, &code);
        let saved = crate::backup_storage::exclusive(|| {
            if let Some(plan) = plan {
                crate::settings::with_source_settings(
                    self.root(),
                    |settings| plan.edit_settings(settings),
                    commit,
                )
            } else if previous.is_none() {
                // Locally installed scripts must not inherit a binding imported
                // for a script that is no longer present on this device.
                crate::settings::with_source_settings(
                    self.root(),
                    |settings| {
                        if let Some(records) = settings["comicSourceProvenance"].as_object_mut() {
                            records.remove(&key);
                        }
                        Ok(())
                    },
                    commit,
                )
            } else {
                commit()
            }
        });
        evaluate(
            &self.engine,
            &format!("__sources.finishChange({},{})", json!(key), saved.is_ok()),
        )?;
        saved?;
        activated
            .as_object_mut()
            .context("Invalid metadata")?
            .remove("token");
        let source = Source {
            metadata: activated,
            file_path: path.to_string_lossy().into_owned(),
            code,
        };
        let result = serde_json::to_string(&source)?;
        {
            let mut state = self
                .state
                .lock()
                .map_err(|_| anyhow!("Source state poisoned"))?;
            if let Some(index) = state.sources.iter().position(|s| s.key() == key) {
                state.sources[index] = source;
            } else {
                state.sources.push(source);
            }
            state.forget_update(&key);
            state.revision += 1;
        }
        drop(_blocked);
        let _ = self
            .engine
            .evaluate(&format!("__sources.init({})", json!(key)));
        Ok(result)
    }
    pub async fn install(
        &self,
        code: String,
        name: String,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        self.commit(code, &name, None, None, cancel).await
    }
    pub async fn save(
        &self,
        key: String,
        code: String,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        self.commit(code, "source.js", Some(&key), None, cancel)
            .await
    }
    pub fn read(&self, key: &str) -> Result<String> {
        Ok(fs::read_to_string(self.find(key)?.file_path)?)
    }
    pub fn begin_edit(&self, key: &str) -> Result<String> {
        let directory = self.directory.join(".edits");
        fs::create_dir_all(&directory)?;
        let mut file = tempfile::Builder::new()
            .prefix("source-")
            .suffix(".js")
            .tempfile_in(directory)?;
        file.write_all(self.read(key)?.as_bytes())?;
        let (_, path) = file.keep()?;
        Ok(path.to_string_lossy().into_owned())
    }
    fn edit_path(&self, path: &str) -> Result<PathBuf> {
        let path = Path::new(path).canonicalize()?;
        ensure!(
            path.parent() == Some(self.directory.join(".edits").canonicalize()?.as_path()),
            "Invalid source edit path"
        );
        Ok(path)
    }
    pub async fn save_edit(
        &self,
        key: String,
        path: String,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        let code = fs::read_to_string(self.edit_path(&path)?)?;
        self.save(key, code, cancel).await
    }
    pub fn discard_edit(&self, path: &str) -> Result<()> {
        fs::remove_file(self.edit_path(path)?)?;
        Ok(())
    }
    pub async fn remove(&self, key: &str, cancel: &HttpCancellation) -> Result<()> {
        let _storage = tokio::select! {
            _ = cancel.cancelled() => anyhow::bail!("Source operation cancelled"),
            guard = crate::backup_storage::OPERATIONS.read() => guard,
        };
        let _mutation = tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=self.mutations.lock()=>guard};
        let source = self.find(key)?;
        let lock = self.engine.source_lock(key);
        let _exclusive = tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=lock.write_owned()=>guard};
        let _blocked = self.block(key, cancel).await?;
        check_cancel(cancel)?;
        evaluate(
            &self.engine,
            &format!("__sources.beginChange({},null)", json!(key)),
        )?;
        let saved = crate::backup_storage::exclusive(|| {
            crate::settings::with_source_settings(
                self.root(),
                |settings| {
                    if let Some(records) = settings["comicSourceProvenance"].as_object_mut() {
                        records.remove(key);
                    }
                    if let Some(order) = settings["comicSourceOrder"].as_array_mut() {
                        order.retain(|item| item != key);
                    }
                    Ok(())
                },
                || Ok(fs::remove_file(&source.file_path)?),
            )
        });
        evaluate(
            &self.engine,
            &format!("__sources.finishChange({},{})", json!(key), saved.is_ok()),
        )?;
        saved?;
        let mut state = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?;
        state.sources.retain(|source| source.key() != key);
        state.forget_update(key);
        state.revision += 1;
        Ok(())
    }
    async fn download(&self, url: &str, cancel: &HttpCancellation) -> Result<Vec<u8>> {
        let parsed = url::Url::parse(url)?;
        ensure!(
            ["http", "https"].contains(&parsed.scheme()),
            "Source URL must use HTTP or HTTPS"
        );
        let options = self.engine.options()?;
        let response = crate::api::http::http_request(
            url.into(),
            "GET".into(),
            vec![
                HttpHeader {
                    name: "cache-time".into(),
                    value: "no".into(),
                },
                HttpHeader {
                    name: "User-Agent".into(),
                    value: options.user_agent,
                },
            ],
            None,
            &HttpUpload::new(),
            false,
            options.http,
            cancel,
        )
        .await?;
        if response.status() != 200 {
            let status = response.status();
            response.close().await;
            return Err(anyhow!("Source download failed: HTTP {status}"));
        }
        let mut bytes = Vec::new();
        while let Some(chunk) = response.next_chunk(cancel).await? {
            bytes.extend(chunk);
        }
        check_cancel(cancel)?;
        Ok(bytes)
    }
    pub async fn install_url(&self, url: String, cancel: &HttpCancellation) -> Result<String> {
        let parsed = url::Url::parse(&url)?;
        let name = parsed
            .path_segments()
            .and_then(|mut segments| segments.next_back())
            .filter(|name| !name.is_empty())
            .unwrap_or("source.js")
            .to_owned();
        let code = String::from_utf8(self.download(&url, cancel).await?)?;
        self.install(code, name, cancel).await
    }
    pub async fn update(&self, key: String, cancel: &HttpCancellation) -> Result<String> {
        self.manual_update(&key, cancel).await
    }
    pub async fn catalog(&self, url: String, cancel: &HttpCancellation) -> Result<String> {
        Ok(serde_json::to_string(
            &self.catalog_entries(&url, cancel).await?,
        )?)
    }
    async fn catalog_entries(&self, url: &str, cancel: &HttpCancellation) -> Result<Vec<Value>> {
        let bytes = self.download(url, cancel).await?;
        let mut entries: Vec<Value> = serde_json::from_slice(&bytes)?;
        let base = url::Url::parse(url)?;
        let mut scripts = HashSet::new();
        for entry in &mut entries {
            let key = entry["key"]
                .as_str()
                .context("Catalog entry requires key")?
                .to_owned();
            for field in ["name", "version"] {
                ensure!(entry[field].is_string(), "Catalog entry requires {field}");
            }
            let path = entry["url"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .or_else(|| entry["fileName"].as_str())
                .context("Catalog entry requires URL or fileName")?;
            let resolved = base.join(path)?;
            ensure!(
                ["http", "https"].contains(&resolved.scheme()) && resolved.host().is_some(),
                "Invalid catalog source URL"
            );
            ensure!(
                scripts.insert((key, resolved.clone())),
                "Duplicate source script in catalog"
            );
            entry["url"] = resolved.to_string().into();
        }
        Ok(entries)
    }
    pub async fn check_updates(
        &self,
        urls: Vec<String>,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        let mut seen_urls = HashSet::new();
        let mut entries = Vec::new();
        let mut fetched = 0usize;
        let mut last_error = None;
        for url in urls {
            check_cancel(cancel)?;
            if !seen_urls.insert(url.clone()) {
                continue;
            }
            match self.catalog(url, cancel).await {
                Ok(catalog) => {
                    fetched += 1;
                    entries.extend(serde_json::from_str::<Vec<Value>>(&catalog)?);
                }
                Err(error) => last_error = Some(error),
            }
        }
        if fetched == 0 {
            if let Some(error) = last_error {
                return Err(error);
            }
        }
        check_cancel(cancel)?;
        let _mutation = tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=self.mutations.lock()=>guard};
        let sources = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .clone();
        let mut updates = BTreeMap::new();
        let settings = self.provider_settings()?;
        for source in sources {
            let key = source.key();
            if settings["comicSourceProvenance"][key]["originId"].is_string() {
                continue;
            }
            let newest = newest_version(
                &self.engine,
                entries
                    .iter()
                    .filter(|entry| entry["key"].as_str() == Some(key)),
            )?;
            if let Some(version) = newest {
                if evaluate(
                    &self.engine,
                    &format!(
                        "__sources.newer({},{})",
                        json!(version),
                        source.metadata["version"]
                    ),
                )? == true
                {
                    updates.insert(key.to_owned(), version);
                }
            }
        }
        check_cancel(cancel)?;
        {
            let mut state = self
                .state
                .lock()
                .map_err(|_| anyhow!("Source state poisoned"))?;
            state.updates = updates.clone();
            state.candidates.clear();
            state.check_errors.clear();
            state.revision += 1;
        }
        Ok(serde_json::to_string(&updates)?)
    }
    pub async fn load(&self, cancel: &HttpCancellation) -> Result<String> {
        let _mutation = self.mutations.lock().await;
        let mut paths = fs::read_dir(&self.directory)?
            .map(|entry| entry.map(|entry| entry.path()))
            .collect::<std::io::Result<Vec<_>>>()?;
        paths.retain(|path| {
            path.is_file() && path.extension().is_some_and(|extension| extension == "js")
        });
        paths.sort();
        let mut candidates = Vec::new();
        let mut errors = Vec::new();
        let mut keys = HashSet::new();
        for path in paths {
            let result = async {
                let code = fs::read_to_string(&path)?;
                let metadata = self.validate(&code, None, cancel).await?;
                let key = metadata["key"].as_str().context("Missing key")?.to_owned();
                ensure!(keys.insert(key), "Duplicate installed source key");
                Ok::<_, anyhow::Error>((path, code, metadata))
            }
            .await;
            match result {
                Ok(candidate) => candidates.push(candidate),
                Err(error) => {
                    check_cancel(cancel)?;
                    errors.push(format!("{error:#}"));
                }
            }
        }
        // A reload of an existing registry fails before touching any live source.
        if !self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .is_empty()
        {
            ensure!(
                errors.is_empty(),
                "Source reload failed: {}",
                errors.join("\n")
            );
        }
        let old = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .clone();
        let mut all_keys: Vec<String> = old
            .iter()
            .map(|s| s.key().to_owned())
            .chain(
                candidates
                    .iter()
                    .map(|(_, _, metadata)| metadata["key"].as_str().unwrap().to_owned()),
            )
            .collect();
        all_keys.sort();
        all_keys.dedup();
        let mut exclusive = Vec::new();
        let mut blocked = Vec::new();
        for key in &all_keys {
            let lock = self.engine.source_lock(key);
            exclusive.push(tokio::select! {_=cancel.cancelled()=>return Err(anyhow!("Source operation cancelled")),guard=lock.write_owned()=>guard});
            blocked.push(self.block(key, cancel).await?);
        }
        let prepared = candidates
            .iter()
            .map(|(_, code, _)| self.prepare(code, None))
            .collect::<Result<Vec<_>>>()?;
        check_cancel(cancel)?;
        let tokens: Vec<_> = prepared
            .iter()
            .map(|candidate| candidate.metadata["token"].clone())
            .collect();
        let removed: Vec<_> = old
            .iter()
            .filter(|source| !keys.contains(source.key()))
            .map(|source| source.key().to_owned())
            .collect();
        let activated = evaluate(
            &self.engine,
            &format!(
                "__sources.activateAll({},{})",
                json!(tokens),
                json!(removed)
            ),
        )?;
        let mut sources = Vec::new();
        for ((path, code, _), metadata) in candidates
            .iter()
            .zip(activated.as_array().context("Invalid activated sources")?)
        {
            sources.push(Source {
                metadata: metadata.clone(),
                file_path: path.to_string_lossy().into_owned(),
                code: code.clone(),
            });
        }
        {
            let mut state = self
                .state
                .lock()
                .map_err(|_| anyhow!("Source state poisoned"))?;
            state.sources = sources.clone();
            state.updates.clear();
            state.candidates.clear();
            state.check_errors.clear();
            state.revision += 1;
        }
        drop(blocked);
        drop(exclusive);
        for source in sources {
            let _ = self
                .engine
                .evaluate(&format!("__sources.init({})", json!(source.key())));
        }
        Ok(
            json!({"snapshot":serde_json::from_str::<Value>(&self.snapshot()?)?,"errors":errors})
                .to_string(),
        )
    }
    pub fn reconcile_pages(&self, settings: Value, added: Option<&str>) -> Result<String> {
        let state = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?;
        let mut result = json!({});
        for field in ["explore_pages", "categories", "favorites", "searchSources"] {
            let mut available = Vec::new();
            let mut additions = Vec::new();
            for source in &state.sources {
                let pages = match field {
                    "explore_pages" => source.metadata["explore_titles"]
                        .as_array()
                        .cloned()
                        .unwrap_or_default(),
                    "categories" => source.metadata["category_title"]
                        .as_str()
                        .map(|s| vec![json!(s)])
                        .unwrap_or_default(),
                    "favorites" => source.metadata["favorites_title"]
                        .as_str()
                        .map(|_| vec![json!(source.key())])
                        .unwrap_or_default(),
                    _ => {
                        if source.metadata["search_enabled"] == true {
                            vec![json!(source.key())]
                        } else {
                            vec![]
                        }
                    }
                };
                if added == Some(source.key()) {
                    additions.extend(pages.clone());
                }
                available.extend(pages);
            }
            let mut selected = if field == "searchSources" && settings[field].is_null() {
                available.clone()
            } else {
                settings[field].as_array().cloned().unwrap_or_default()
            };
            if field == "favorites" {
                // Earlier Edge versions stored display names. Folder navigation uses source keys.
                let mut keys = Vec::new();
                for entry in selected {
                    if available.contains(&entry) {
                        keys.push(entry);
                    } else if entry.is_string() {
                        keys.extend(
                            state
                                .sources
                                .iter()
                                .filter(|source| source.metadata["favorites_title"] == entry)
                                .map(|source| json!(source.key())),
                        );
                    }
                }
                selected = keys;
            } else {
                selected.retain(|value| available.contains(value));
            }
            for page in additions {
                if !selected.contains(&page) {
                    selected.push(page);
                }
            }
            let mut seen = HashSet::new();
            selected.retain(|value| seen.insert(value.to_string()));
            result[field] = selected.into();
        }
        Ok(result.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn code(version: &str) -> String {
        format!("class Sample extends ComicSource {{ name='Sample';key='sample';version={};comic={{loadInfo:()=>({{title:'usable',cover:'cover',tags:{{}}}})}};}}",json!(version))
    }
    fn fixture() -> Result<(tempfile::TempDir, Arc<Manager>)> {
        let directory = tempfile::tempdir()?;
        let options = serde_json::from_value(
            json!({"data_path":directory.path(),"version":"1.6.3","locale":"zh_CN","platform":"test","user_agent":"test",
            "http":{"proxy":null,"dns_overrides":{},"tls_sni":true,"verify_certificates":true,"connect_timeout_ms":1000,"receive_timeout_ms":1000,"max_redirects":5}}),
        )?;
        let manager = Arc::new(Manager::open(Arc::new(Engine::open(options)?))?);
        Ok((directory, manager))
    }
    fn version(manager: &Manager) -> Result<Value> {
        evaluate(&manager.engine, "ComicSource.sources.sample.version")
    }

    #[tokio::test]
    async fn catalog_switching_and_updates_stay_with_the_selected_provider() -> Result<()> {
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        let (_directory, manager) = fixture()?;
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}", server.local_addr()?);
        let catalog = |name: &str, version: &str| json!({"name":name,"key":"sample","version":version,"fileName":format!("{name}.js")});
        let routes = Arc::new(Mutex::new(HashMap::from([
            (
                "/a.json".to_string(),
                json!([catalog("a", "2.0.0"), catalog("alternate", "9.0.0")]).to_string(),
            ),
            (
                "/b.json".to_string(),
                json!([catalog("b", "5.0.0")]).to_string(),
            ),
            ("/a.js".to_string(), code("2.0.0")),
            (
                "/b.js".to_string(),
                code("5.0.0").replace("key='sample'", "key='wrong'"),
            ),
        ])));
        let replies = routes.clone();
        let http = tokio::spawn(async move {
            while let Ok((socket, _)) = server.accept().await {
                let mut stream = BufReader::new(socket);
                let mut line = String::new();
                if stream.read_line(&mut line).await.is_err() {
                    break;
                }
                let data = replies
                    .lock()
                    .unwrap()
                    .get(line.split_whitespace().nth(1).unwrap_or(""))
                    .cloned();
                let (status, body) =
                    data.map_or(("404 Not Found", String::new()), |body| ("200 OK", body));
                let _ = stream.get_mut().write_all(format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await;
            }
        });
        let edit = |change: &dyn Fn(&mut Value)| {
            crate::settings::with_source_settings(
                manager.root(),
                |settings| {
                    change(settings);
                    Ok(())
                },
                || Ok(()),
            )
        };
        edit(&|settings| {
            settings["comicSourceLibraries"] = json!([
                {"id":"b","url":format!("{base}/b.json"),"enabled":true},
                {"id":"a","url":format!("{base}/a.json"),"enabled":true}
            ]);
            settings["autoUpdateComicSources"] = true.into();
        })?;
        let cancel = HttpCancellation::new();
        manager
            .install(code("1.0.0"), "custom.js".into(), &cancel)
            .await?;
        assert_eq!(manager.check_bound_updates(&cancel).await?, "{}");
        assert!(manager
            .apply_provider("a", "sample", "bind", None, &cancel)
            .await
            .is_err());
        manager
            .apply_provider(
                "a",
                "sample",
                "bind",
                Some(&format!("{base}/a.js")),
                &cancel,
            )
            .await?;
        assert_eq!(version(&manager)?, "1.0.0");
        assert_eq!(
            serde_json::from_str::<Value>(&manager.check_bound_updates(&cancel).await?)?,
            json!({"sample":"2.0.0"})
        );
        let path = manager.find("sample")?.file_path;
        assert!(manager
            .apply_provider("b", "sample", "switch", None, &cancel)
            .await
            .is_err());
        assert_eq!(
            manager.provider_settings()?["comicSourceProvenance"]["sample"]["originId"],
            "a"
        );
        assert_eq!(fs::read_to_string(&path)?, code("1.0.0"));
        assert!(manager
            .apply_provider("b", "sample", "autoUpdate", None, &cancel)
            .await
            .is_err());

        // Change policy after download/validation but before the source lock can be acquired.
        let reader = manager.engine.source_lock("sample").read_owned().await;
        let worker = manager.clone();
        let job = crate::script::executor().spawn(async move {
            worker
                .apply_provider("a", "sample", "autoUpdate", None, &HttpCancellation::new())
                .await
        });
        tokio::time::timeout(Duration::from_secs(5), async {
            while manager.mutations.try_lock().is_ok() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await?;
        edit(&|settings| {
            settings["autoUpdateComicSources"] = false.into();
        })?;
        drop(reader);
        assert!(job.await?.is_err());
        assert_eq!(version(&manager)?, "1.0.0");
        assert_eq!(fs::read_to_string(&path)?, code("1.0.0"));
        manager
            .apply_provider("a", "sample", "update", None, &cancel)
            .await?;
        assert_eq!(version(&manager)?, "2.0.0");

        routes.lock().unwrap().insert("/b.js".into(), code("5.0.0"));
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            // Deny replacement after validation and the binding write both succeed.
            let locked = fs::OpenOptions::new()
                .read(true)
                .share_mode(0)
                .open(&path)?;
            assert!(manager
                .apply_provider("b", "sample", "switch", None, &cancel)
                .await
                .is_err());
            assert_eq!(version(&manager)?, "2.0.0");
            assert_eq!(
                manager.provider_settings()?["comicSourceProvenance"]["sample"]["originId"],
                "a"
            );
            drop(locked);
            assert_eq!(fs::read_to_string(&path)?, code("2.0.0"));
        }
        manager
            .apply_provider("b", "sample", "switch", None, &cancel)
            .await?;
        assert_eq!(version(&manager)?, "5.0.0");
        assert_eq!(manager.find("sample")?.file_path, path);
        routes
            .lock()
            .unwrap()
            .insert("/b.json".into(), json!([catalog("b", "6.0.0")]).to_string());
        assert_eq!(
            serde_json::from_str::<Value>(&manager.check_bound_updates(&cancel).await?)?,
            json!({"sample":"6.0.0"})
        );
        edit(&|settings| settings["comicSourceLibraries"][0]["enabled"] = false.into())?;
        assert_eq!(
            serde_json::from_str::<Value>(&manager.snapshot()?)?["updates"],
            json!({})
        );
        assert!(manager.update("sample".into(), &cancel).await.is_err());
        manager.load(&cancel).await?;
        assert_eq!(
            manager.provider_settings()?["comicSourceProvenance"]["sample"]["originId"],
            "b"
        );
        assert_eq!(version(&manager)?, "5.0.0");
        manager.remove("sample", &cancel).await?;
        assert!(manager.provider_settings()?["comicSourceProvenance"]["sample"].is_null());
        manager
            .apply_provider(
                "a",
                "sample",
                "install",
                Some(&format!("{base}/a.js")),
                &cancel,
            )
            .await?;
        assert_eq!(
            manager.provider_settings()?["comicSourceProvenance"]["sample"]["originId"],
            "a"
        );
        routes.lock().unwrap().insert("/a.json".into(), json!([
            catalog("a","3.0.0"), {"name":"Extra","key":"extra","version":"2.0.0","fileName":"extra.js"}
        ]).to_string());
        manager
            .install(
                code("1.0.0").replace("key='sample'", "key='extra'"),
                "extra.js".into(),
                &cancel,
            )
            .await?;
        manager
            .apply_provider("a", "extra", "bind", None, &cancel)
            .await?;
        assert_eq!(
            serde_json::from_str::<Value>(&manager.check_bound_updates(&cancel).await?)?,
            json!({"sample":"3.0.0","extra":"2.0.0"})
        );
        let snapshot = manager.snapshot()?;
        assert_eq!(
            serde_json::from_str::<Value>(&snapshot)?["updateLibraries"],
            json!({"extra":"a","sample":"a"})
        );
        for _ in 0..20 {
            assert_eq!(manager.snapshot()?, snapshot);
        }
        http.abort();
        Ok(())
    }
    #[tokio::test]
    async fn source_init_can_update_a_setting_default_without_losing_its_definition() -> Result<()>
    {
        let (_directory, manager) = fixture()?;
        let source = code("1.0.0").replace(
            "comic={",
            "settings={base_url:{type:'input',default:'api.example.com'}};\
             init(){this.settings.base_url='new.example.com'};\
             get apiUrl(){return `https://${this.loadSetting('base_url')}`};comic={",
        );
        manager
            .install(source, "sample.js".into(), &HttpCancellation::new())
            .await?;
        assert_eq!(
            evaluate(&manager.engine, "ComicSource.sources.sample.apiUrl",)?,
            "https://new.example.com"
        );
        assert_eq!(
            evaluate(
                &manager.engine,
                "__venera.sourceSettings('sample').base_url.type",
            )?,
            "input"
        );
        assert_eq!(
            evaluate(
                &manager.engine,
                "__venera.sourceSettings('sample').base_url.effectiveValue",
            )?,
            "new.example.com"
        );
        Ok(())
    }
    #[tokio::test]
    async fn invalid_updates_duplicate_keys_and_version_limits_preserve_old_source() -> Result<()> {
        let (_directory, manager) = fixture()?;
        let cancel = HttpCancellation::new();
        manager
            .install(code("1.0.0"), "sample.js".into(), &cancel)
            .await?;
        let old = manager.read("sample")?;
        let invalid=vec![
            "invalid script".to_owned(),
            code("2.0.0").replace("key='sample'","key='other'"),
            code("2.0.0").replace("comic={","minAppVersion='99.0.0';comic={"),
            code("2.0.0").replace("comic={","explore=[{title:'Broken',type:'unknown'}];comic={"),
            code("2.0.0").replace("comic={","settings={bad:1};comic={"),
            code("2.0.0").replace("comic={","search={optionList:[{options:[],type:5}]};comic={"),
            code("2.0.0").replace("comic={","category={title:'Categories',parts:[{name:'part',type:'fixed',categories:[{label:'bad',target:'search'}]}]};comic={"),
            code("2.0.0").replace("comic={","account={registerWebsite:5};comic={"),
            code("2.0.0").replace("comic={","constructor(){super();this.saveData('sideEffect',true);}comic={"),
            // Isolated validation succeeds, but preparation in the live registry fails.
            code("2.0.0").replace("comic={","constructor(){super();if(ComicSource.sources.sample)throw Error('live preparation failed');}comic={"),
        ];
        for candidate in invalid {
            assert!(manager
                .save("sample".into(), candidate, &cancel)
                .await
                .is_err());
            assert_eq!(manager.read("sample")?, old);
            assert_eq!(version(&manager)?, "1.0.0");
            assert_eq!(
                evaluate(
                    &manager.engine,
                    "ComicSource.sources.sample.comic.loadInfo().title"
                )?,
                "usable"
            );
        }
        assert!(manager
            .install(code("2.0.0"), "duplicate.js".into(), &cancel)
            .await
            .is_err());
        assert_eq!(fs::read_dir(&manager.directory)?.count(), 1);
        assert!(
            crate::script::source_data(_directory.path().to_str().unwrap(), "sample")?
                ["sideEffect"]
                .is_null()
        );
        Ok(())
    }
    #[tokio::test]
    async fn installs_keep_existing_filenames_and_edits_commit_only_valid_scripts() -> Result<()> {
        let (_directory, manager) = fixture()?;
        let cancel = HttpCancellation::new();
        manager
            .install(code("1.0.0"), "custom-name.js".into(), &cancel)
            .await?;
        let path = manager.find("sample")?.file_path;
        let draft = manager.begin_edit("sample")?;
        fs::write(&draft, "invalid")?;
        assert!(manager
            .save_edit("sample".into(), draft.clone(), &cancel)
            .await
            .is_err());
        assert_eq!(version(&manager)?, "1.0.0");
        fs::write(&draft, code("2.0.0"))?;
        manager
            .save_edit("sample".into(), draft.clone(), &cancel)
            .await?;
        assert_eq!(manager.find("sample")?.file_path, path);
        assert_eq!(version(&manager)?, "2.0.0");
        manager.discard_edit(&draft)?;
        assert!(!Path::new(&draft).exists());
        assert!(manager.discard_edit(&path).is_err());
        manager.remove("sample", &cancel).await?;
        assert!(!Path::new(&path).exists());
        assert!(evaluate(&manager.engine, "ComicSource.sources.sample==null")? == true);
        Ok(())
    }
    #[tokio::test]
    async fn newest_version_across_repositories_is_selected() -> Result<()> {
        let (_directory, manager) = fixture()?;
        let entries = [
            json!({"key":"sample","version":"1.0.0"}),
            json!({"key":"sample","version":"1.2.0"}),
            json!({"key":"sample","version":"1.1.5"}),
            json!({"key":"other","version":"9.0.0"}),
        ];
        let newest = newest_version(
            &manager.engine,
            entries
                .iter()
                .filter(|entry| entry["key"].as_str() == Some("sample")),
        )?;
        assert_eq!(newest.as_deref(), Some("1.2.0"));
        assert_eq!(newest_version(&manager.engine, std::iter::empty())?, None);
        Ok(())
    }

    #[tokio::test]
    async fn cancelling_a_waiting_update_preserves_files_and_unblocks_source_calls() -> Result<()> {
        let (_directory, manager) = fixture()?;
        manager
            .install(code("1.0.0"), "sample.js".into(), &HttpCancellation::new())
            .await?;
        let read = manager.engine.source_lock("sample").read_owned().await;
        let cancel = Arc::new(HttpCancellation::new());
        let worker = manager.clone();
        let token = cancel.clone();
        let update = crate::script::executor()
            .spawn(async move { worker.save("sample".into(), code("2.0.0"), &token).await });
        tokio::time::sleep(Duration::from_millis(30)).await;
        cancel.cancel();
        assert!(tokio::time::timeout(Duration::from_secs(2), update)
            .await??
            .is_err());
        assert_eq!(version(&manager)?, "1.0.0");
        assert_eq!(manager.read("sample")?, code("1.0.0"));
        drop(read);
        manager
            .save("sample".into(), code("2.0.0"), &HttpCancellation::new())
            .await?;
        assert_eq!(version(&manager)?, "2.0.0");
        Ok(())
    }
    #[tokio::test]
    async fn update_waits_for_javascript_calls_and_rejects_retired_callback_handles() -> Result<()>
    {
        let (_directory, manager) = fixture()?;
        let old=code("1.0.0").replace("comic={","get settings(){return {action:{callback:()=>new Promise(resolve=>globalThis.finishSourceCall=()=>resolve('old'))}}} comic={");
        manager
            .install(old, "sample.js".into(), &HttpCancellation::new())
            .await?;
        let handle: Value = serde_json::from_str(
            &manager
                .engine
                .evaluate("ComicSource.sources.sample.settings.action.callback")?,
        )?;
        let promise: Value = serde_json::from_str(
            &manager
                .engine
                .evaluate("ComicSource.sources.sample.settings.action.callback()")?,
        )?;
        let worker = manager.clone();
        let update = crate::script::executor().spawn(async move {
            worker
                .save("sample".into(), code("2.0.0"), &HttpCancellation::new())
                .await
        });
        tokio::time::sleep(Duration::from_millis(30)).await;
        assert_eq!(version(&manager)?, "1.0.0");
        manager.engine.evaluate("finishSourceCall()")?;
        manager.engine.promise(promise[1].as_u64().unwrap()).await?;
        tokio::time::timeout(Duration::from_secs(2), update).await???;
        assert_eq!(version(&manager)?, "2.0.0");
        assert!(manager
            .engine
            .query(format!("__venera.call({},['array',[]])", handle[1]))
            .is_err());
        Ok(())
    }
    #[tokio::test]
    async fn load_handles_legacy_filenames_and_reports_duplicate_or_invalid_files() -> Result<()> {
        let (_directory, manager) = fixture()?;
        fs::write(manager.directory.join("a-legacy-name.js"), code("1.0.0"))?;
        fs::write(manager.directory.join("b-duplicate.js"), code("2.0.0"))?;
        fs::write(manager.directory.join("c-invalid.js"), "invalid")?;
        let result: Value = serde_json::from_str(&manager.load(&HttpCancellation::new()).await?)?;
        assert_eq!(result["snapshot"]["sources"].as_array().unwrap().len(), 1);
        assert_eq!(result["errors"].as_array().unwrap().len(), 2);
        assert_eq!(version(&manager)?, "1.0.0");
        assert!(manager.load(&HttpCancellation::new()).await.is_err());
        assert_eq!(version(&manager)?, "1.0.0");
        Ok(())
    }
    #[tokio::test]
    async fn category_and_option_compatibility_rules_execute_in_the_backend() -> Result<()> {
        let (_directory, manager) = fixture()?;
        let source=code("1.0.0").replace("comic={",r#"category={title:'Categories',parts:[{name:'genre',type:'fixed',categories:['action'],itemType:'search_with_namespace'}]};
            favorites={loadComics:()=>({comics:[]})};
            search={optionList:[{label:'Sort',options:['new-New-first','invalid']}],load:()=>({comics:[]})};
            explore=[{title:'Explore',type:'multiPageComicList',load:()=>({comics:[]})}];comic={"#);
        manager
            .install(source, "sample.js".into(), &HttpCancellation::new())
            .await?;
        assert_eq!(evaluate(&manager.engine,"ComicSource.sources.sample.category.parts[0].categories[0].target.attributes.keyword")?,"genre:action");
        assert_eq!(
            evaluate(
                &manager.engine,
                "ComicSource.sources.sample.search.optionList[0]._options"
            )?,
            json!({"new":"New-first"})
        );
        let pages: Value = serde_json::from_str(&manager.reconcile_pages(
            json!({"explore_pages":["removed","Explore","Explore"]}),
            Some("sample"),
        )?)?;
        assert_eq!(
            pages,
            json!({"explore_pages":["Explore"],"categories":["Categories"],"favorites":["sample"],"searchSources":["sample"]})
        );
        for (saved, expected) in [
            (json!(["removed", "Sample", "sample"]), json!(["sample"])),
            (json!([]), json!([])),
        ] {
            let pages: Value =
                serde_json::from_str(&manager.reconcile_pages(json!({"favorites": saved}), None)?)?;
            assert_eq!(pages["favorites"], expected);
        }
        Ok(())
    }
    #[tokio::test]
    async fn concurrent_installs_commit_one_copy_and_cancelled_installs_create_no_files(
    ) -> Result<()> {
        let (_directory, manager) = fixture()?;
        let cancel = HttpCancellation::new();
        cancel.cancel();
        assert!(manager
            .install(code("1.0.0"), "sample.js".into(), &cancel)
            .await
            .is_err());
        assert_eq!(fs::read_dir(&manager.directory)?.count(), 0);
        let first = manager.clone();
        let second = Arc::new(Manager::open(manager.engine.clone())?);
        let first = crate::script::executor().spawn(async move {
            first
                .install(code("1.0.0"), "sample.js".into(), &HttpCancellation::new())
                .await
        });
        let second = crate::script::executor().spawn(async move {
            second
                .install(code("2.0.0"), "another.js".into(), &HttpCancellation::new())
                .await
        });
        let (first, second) = tokio::join!(first, second);
        assert_ne!(first?.is_ok(), second?.is_ok());
        assert_eq!(fs::read_dir(&manager.directory)?.count(), 1);
        assert_eq!(manager.state.lock().unwrap().sources.len(), 1);
        Ok(())
    }
    #[cfg(windows)]
    #[tokio::test]
    async fn file_replacement_failure_does_not_change_runtime_registration() -> Result<()> {
        use std::os::windows::fs::OpenOptionsExt;
        let (_directory, manager) = fixture()?;
        let cancel = HttpCancellation::new();
        manager
            .install(code("1.0.0"), "sample.js".into(), &cancel)
            .await?;
        let path = manager.find("sample")?.file_path;
        let locked = fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&path)?;
        assert!(manager
            .save("sample".into(), code("2.0.0"), &cancel)
            .await
            .is_err());
        assert_eq!(version(&manager)?, "1.0.0");
        assert_eq!(
            evaluate(
                &manager.engine,
                "ComicSource.sources.sample.comic.loadInfo().title"
            )?,
            "usable"
        );
        drop(locked);
        assert_eq!(manager.read("sample")?, code("1.0.0"));
        assert_eq!(fs::read_dir(&manager.directory)?.count(), 1);
        Ok(())
    }
}
