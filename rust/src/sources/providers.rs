use super::*;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Offer {
    pub library: String,
    catalog_url: String,
    pub url: String,
    pub version: String,
    checked_binding: Option<Value>,
}

fn filename(url: &str) -> Option<String> {
    url::Url::parse(url)
        .ok()?
        .path_segments()?
        .next_back()
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
}

fn libraries(settings: &Value) -> impl Iterator<Item = &Value> {
    settings["comicSourceLibraries"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|library| library["enabled"] != false)
}

fn library<'a>(settings: &'a Value, id: &str) -> Result<&'a Value> {
    libraries(settings)
        .find(|library| library["id"].as_str() == Some(id))
        .context("Source library is disabled or no longer available")
}

fn origin<'a>(settings: &'a Value, key: &str) -> Option<&'a str> {
    settings["comicSourceProvenance"][key]["originId"].as_str()
}

impl Offer {
    fn from_entry(library: &Value, entry: &Value) -> Result<Self> {
        Ok(Self {
            library: library["id"]
                .as_str()
                .context("Invalid library ID")?
                .to_owned(),
            catalog_url: library["url"]
                .as_str()
                .context("Invalid library URL")?
                .to_owned(),
            url: entry["url"]
                .as_str()
                .context("Invalid source URL")?
                .to_owned(),
            version: entry["version"]
                .as_str()
                .context("Missing source version")?
                .to_owned(),
            checked_binding: None,
        })
    }

    fn check_library(&self, settings: &Value) -> Result<()> {
        ensure!(
            library(settings, &self.library)?["url"] == self.catalog_url,
            "Source library URL changed"
        );
        Ok(())
    }

    pub(super) fn current(&self, source: &Source, settings: &Value) -> bool {
        self.check_library(settings).is_ok()
            && self
                .checked_binding
                .as_ref()
                .is_none_or(|checked| *checked == settings["comicSourceProvenance"][source.key()])
            && match origin(settings, source.key()) {
                Some(id) => id == self.library,
                None => source.metadata["url"] == self.url,
            }
    }
}

#[derive(Copy, Clone, PartialEq)]
pub(super) enum Mode {
    Install,
    Bind,
    Switch,
    Update,
    AutoUpdate,
}

impl Mode {
    fn parse(value: &str) -> Result<Self> {
        Ok(match value {
            "install" => Self::Install,
            "bind" => Self::Bind,
            "switch" => Self::Switch,
            "update" => Self::Update,
            "autoUpdate" => Self::AutoUpdate,
            _ => anyhow::bail!("Unknown provider action"),
        })
    }
    fn updating(self) -> bool {
        matches!(self, Self::Update | Self::AutoUpdate)
    }
}

pub(super) struct Plan<'a> {
    pub key: String,
    provider: Option<(Mode, &'a Offer)>,
    binding: Value,
    pub source: Option<Source>,
}

impl Plan<'_> {
    pub(super) fn installing(&self) -> bool {
        matches!(self.provider, Some((Mode::Install, _)))
    }
    pub(super) fn update_offer(&self) -> Option<&Offer> {
        self.provider
            .filter(|(mode, _)| mode.updating())
            .map(|(_, offer)| offer)
    }
    fn check(&self, settings: &Value) -> Result<()> {
        ensure!(
            settings["comicSourceProvenance"][&self.key] == self.binding,
            "Source binding changed; check again"
        );
        let Some((mode, offer)) = self.provider else {
            ensure!(
                origin(settings, &self.key).is_none(),
                "Bound sources require a checked catalog update"
            );
            return Ok(());
        };
        offer.check_library(settings)?;
        if mode.updating() {
            ensure!(
                self.source
                    .as_ref()
                    .is_some_and(|s| offer.current(s, settings)),
                "Source update candidate changed"
            );
            if mode == Mode::AutoUpdate {
                ensure!(
                    settings["autoUpdateComicSources"] == true
                        && origin(settings, &self.key) == Some(&offer.library),
                    "Automatic source update is no longer enabled for this provider"
                );
            }
        } else if mode == Mode::Bind {
            ensure!(
                origin(settings, &self.key).is_none(),
                "Source is already bound"
            );
        }
        Ok(())
    }

    pub(super) fn edit_settings(&self, settings: &mut Value) -> Result<()> {
        self.check(settings)?;
        let Some((mode, offer)) = self.provider else {
            return Ok(());
        };
        // Manual update of an unbound script does not opt it into automatic updates.
        if !mode.updating() || origin(settings, &self.key).is_some() {
            let record = &mut settings["comicSourceProvenance"][&self.key];
            let mut ids = record["libraryIds"].as_array().cloned().unwrap_or_default();
            if !ids.iter().any(|id| id == &offer.library) {
                ids.push(json!(offer.library));
            }
            *record = json!({"originId": offer.library, "updateLibraryId": offer.library,
                "libraryIds":ids, "sourceFileName":filename(&offer.url), "sourceUrl":offer.url});
        }
        Ok(())
    }
}

impl Manager {
    pub(super) fn root(&self) -> &str {
        self.directory
            .parent()
            .and_then(Path::to_str)
            .expect("data path supplied as a string")
    }

    pub(super) fn provider_settings(&self) -> Result<Value> {
        let _guard = crate::backup_storage::access();
        Ok(crate::settings::load(self.root())?["settings"].take())
    }

    fn candidate(&self, key: &str) -> Result<Offer> {
        self.state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .candidates
            .get(key)
            .cloned()
            .context("Source update candidate changed; check again")
    }

    pub(super) async fn manual_update(
        &self,
        key: &str,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        if let Ok(offer) = self.candidate(key) {
            return self
                .apply_provider(&offer.library, key, "update", None, cancel)
                .await;
        }
        let settings = self.provider_settings()?;
        ensure!(
            origin(&settings, key).is_none(),
            "Bound sources require a checked catalog update"
        );
        let source = self.find(key)?;
        let url = source.metadata["url"]
            .as_str()
            .context("Invalid source URL")?
            .to_owned();
        let plan = Plan {
            key: key.into(),
            provider: None,
            source: Some(source),
            binding: settings["comicSourceProvenance"][key].clone(),
        };
        let code = String::from_utf8(self.download(&url, cancel).await?)?;
        self.commit(code, "source.js", Some(key), Some(&plan), cancel)
            .await
    }

    pub(super) fn recheck_plan(&self, plan: &Plan) -> Result<()> {
        let state = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?;
        let current = state.sources.iter().find(|s| s.key() == plan.key);
        ensure!(
            current.map(|s| (&s.file_path, &s.code))
                == plan.source.as_ref().map(|s| (&s.file_path, &s.code)),
            "Installed source changed; retry"
        );
        if let Some(offer) = plan.update_offer() {
            ensure!(
                state.candidates.get(&plan.key) == Some(offer),
                "Source update candidate changed; check again"
            );
        }
        Ok(())
    }

    pub async fn apply_provider(
        &self,
        library_id: &str,
        key: &str,
        mode: &str,
        expected_url: Option<&str>,
        cancel: &HttpCancellation,
    ) -> Result<String> {
        let mode = Mode::parse(mode)?;
        let settings = self.provider_settings()?;
        let lib = library(&settings, library_id)?;
        let source = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .iter()
            .find(|s| s.key() == key)
            .cloned();
        ensure!(
            (mode == Mode::Install) == source.is_none(),
            "Installed source changed; retry"
        );
        let offer = if mode.updating() {
            let offer = self.candidate(key)?;
            ensure!(
                offer.library == library_id && expected_url.is_none_or(|url| offer.url == url),
                "Source update candidate changed; check again"
            );
            offer
        } else {
            let entries = self
                .catalog_entries(lib["url"].as_str().context("Invalid library URL")?, cancel)
                .await?;
            let mut entries = entries.iter().filter(|entry| {
                entry["key"] == key && expected_url.is_none_or(|url| entry["url"] == url)
            });
            let entry = entries
                .next()
                .context("Source is no longer offered by the selected library")?;
            ensure!(
                entries.next().is_none(),
                "Choose a specific script from this library"
            );
            Offer::from_entry(lib, entry)?
        };
        let plan = Plan {
            key: key.into(),
            provider: Some((mode, &offer)),
            binding: settings["comicSourceProvenance"][key].clone(),
            source,
        };
        plan.check(&settings)?;
        if mode == Mode::Bind {
            let _restore = tokio::select! { _ = cancel.cancelled() => anyhow::bail!("Source operation cancelled"), guard = crate::backup_storage::OPERATIONS.read() => guard };
            let _mutation = self.mutations.lock().await;
            check_cancel(cancel)?;
            self.recheck_plan(&plan)?;
            let result =
                serde_json::to_string(plan.source.as_ref().context("Comic source not found")?)?;
            crate::backup_storage::exclusive(|| {
                crate::settings::with_source_settings(
                    self.root(),
                    |settings| plan.edit_settings(settings),
                    || Ok(()),
                )
            })?;
            let mut state = self
                .state
                .lock()
                .map_err(|_| anyhow!("Source state poisoned"))?;
            state.forget_update(key);
            state.revision += 1;
            return Ok(result);
        }
        let code = String::from_utf8(self.download(&offer.url, cancel).await?)?;
        let name = filename(&offer.url).unwrap_or_else(|| "source.js".into());
        self.commit(code, &name, Some(key), Some(&plan), cancel)
            .await
    }

    pub async fn check_bound_updates(&self, cancel: &HttpCancellation) -> Result<String> {
        let before = self.provider_settings()?;
        let mut catalogs = Vec::new();
        let mut errors = Vec::new();
        for library in libraries(&before) {
            let url = library["url"]
                .as_str()
                .context("Invalid source library URL")?;
            match self.catalog_entries(url, cancel).await {
                Ok(entries) => catalogs.push((library, entries)),
                Err(error) => errors.push(format!(
                    "{}: {error:#}",
                    library["name"].as_str().unwrap_or(url)
                )),
            }
            check_cancel(cancel)?;
        }
        let _mutation = self.mutations.lock().await;
        check_cancel(cancel)?;
        let settings = self.provider_settings()?;
        let sources = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?
            .sources
            .clone();
        let mut candidates = HashMap::new();
        for source in &sources {
            let key = source.key();
            let record = &settings["comicSourceProvenance"][key];
            for (lib, entries) in &catalogs {
                let Some(id) = lib["id"].as_str() else {
                    continue;
                };
                if library(&settings, id).is_err()
                    || origin(&settings, key).is_some_and(|bound| bound != id)
                {
                    continue;
                }
                let same_key = entries
                    .iter()
                    .filter(|entry| entry["key"] == key)
                    .collect::<Vec<_>>();
                let endpoint = if origin(&settings, key).is_none() {
                    &source.metadata["url"]
                } else {
                    &record["sourceUrl"]
                };
                let entry = same_key
                    .iter()
                    .copied()
                    .find(|entry| entry["url"] == *endpoint)
                    .or_else(|| {
                        origin(&settings, key)?;
                        let mut matches = same_key.iter().copied().filter(|entry| {
                            record["sourceFileName"].as_str().is_none_or(|name| {
                                entry["url"].as_str().and_then(filename).as_deref() == Some(name)
                            })
                        });
                        let first = matches.next()?;
                        matches.next().is_none().then_some(first)
                    });
                let Some(entry) = entry else { continue };
                let mut offer = Offer::from_entry(lib, entry)?;
                offer.checked_binding = Some(record.clone());
                if !offer.current(source, &settings) {
                    continue;
                }
                match evaluate(
                    &self.engine,
                    &format!(
                        "__sources.newer({},{})",
                        json!(offer.version),
                        source.metadata["version"]
                    ),
                ) {
                    Ok(value) if value == true => {
                        candidates.insert(key.to_owned(), offer);
                    }
                    Err(error) => errors.push(format!("{key}: {error:#}")),
                    _ => {}
                }
                break;
            }
        }
        check_cancel(cancel)?;
        let mut state = self
            .state
            .lock()
            .map_err(|_| anyhow!("Source state poisoned"))?;
        state.updates = candidates
            .iter()
            .map(|(key, offer)| (key.clone(), offer.version.clone()))
            .collect();
        state.candidates = candidates;
        state.check_errors = errors;
        state.revision += 1;
        if catalogs.is_empty() && !state.check_errors.is_empty() {
            anyhow::bail!("{}", state.check_errors.join("\n"));
        }
        Ok(serde_json::to_string(&state.updates)?)
    }
}
