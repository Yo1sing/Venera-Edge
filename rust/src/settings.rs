use crate::atomic_file::write_json as atomic_json;
use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::{fs, path::Path, sync::Mutex};

// Serializes writes within this process, including callers on FRB's worker pool.
static WRITES: Mutex<()> = Mutex::new(());
const DEVICE_ONLY: &[&str] = &[
    "proxy",
    "authorizationRequired",
    "recordReadingStatistics",
    "customImageProcessing",
    "webdav",
    "disableSyncFields",
    "deviceId",
];

fn read_optional(path: &Path) -> Result<Option<Value>> {
    match fs::read(path) {
        Ok(bytes) => {
            Ok(Some(serde_json::from_slice(&bytes).with_context(|| {
                format!("Invalid JSON in {}", path.display())
            })?))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

pub fn load(directory: &str) -> Result<Value> {
    let data =
        read_optional(&Path::new(directory).join("appdata.json"))?.unwrap_or_else(|| json!({}));
    let mut settings = crate::settings_edits::normalize(&data["settings"]);
    if settings["deviceId"].as_str().unwrap_or_default().is_empty() {
        settings["deviceId"] = uuid::Uuid::new_v4().to_string().into();
    }
    let history = data["searchHistory"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect::<Vec<_>>();
    let mut implicit = load_implicit(directory)?;
    if !implicit["webdavAutoSync"].is_boolean() {
        implicit["webdavAutoSync"] = json!(settings["webdav"]
            .as_array()
            .is_some_and(|settings| !settings.is_empty()));
    }
    Ok(json!({ "settings":settings, "searchHistory": history, "implicitData": implicit }))
}

fn excluded(settings: &Value) -> Vec<String> {
    settings["disableSyncFields"]
        .as_str()
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect()
}

pub fn save(directory: &str, data: Value) -> Result<()> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    save_locked(directory, data)
}

fn save_locked(directory: &str, mut data: Value) -> Result<()> {
    ensure!(
        data["settings"].is_object() && data["searchHistory"].is_array(),
        "Invalid appdata snapshot"
    );
    // A UI snapshot taken during a WebDAV upload must not rewind its revision.
    if let Some(previous) = read_optional(&Path::new(directory).join("appdata.json"))? {
        if let Some(version) = previous["settings"]["dataVersion"].as_u64() {
            if version > data["settings"]["dataVersion"].as_u64().unwrap_or(0) {
                data["settings"]["dataVersion"] = version.into();
            }
        }
    }
    // syncdata always exists, even with no custom exclusions.
    atomic_json(
        &Path::new(directory).join("syncdata.json"),
        &sync_snapshot(data.clone()),
    )?;
    atomic_json(&Path::new(directory).join("appdata.json"), &data)?;
    Ok(())
}

pub fn sync_snapshot(mut data: Value) -> Value {
    let exclusions = excluded(&data["settings"]);
    if let Some(settings) = data["settings"].as_object_mut() {
        for key in exclusions {
            if key != "dataVersion" {
                settings.remove(&key);
            }
        }
        for key in DEVICE_ONLY {
            settings.remove(*key);
        }
    }
    if let Some(data) = data.as_object_mut() {
        data.remove("implicitData");
    }
    data
}

pub fn advance_revision(directory: &str, webdav: &Value, version: u64) -> Result<()> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    let mut data = load(directory)?;
    ensure!(
        &data["settings"]["webdav"] == webdav,
        "WebDAV configuration changed during upload"
    );
    if data["settings"]["dataVersion"].as_u64().unwrap_or(0) < version {
        data["settings"]["dataVersion"] = version.into();
        data.as_object_mut().unwrap().remove("implicitData");
        save_locked(directory, data)?;
    }
    Ok(())
}

pub fn edit(directory: &str, edits: Vec<crate::settings_edits::Edit>) -> Result<String> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    let mut data = load(directory)?;
    let before = data.clone();
    let rejected = crate::settings_edits::apply(&mut data, edits, false)?;
    let root = Path::new(directory);
    let changed = data != before;
    let mut persisted = data.clone();
    persisted.as_object_mut().unwrap().remove("implicitData");
    if read_optional(&root.join("appdata.json"))?.as_ref() != Some(&persisted)
        || read_optional(&root.join("syncdata.json"))?.as_ref()
            != Some(&sync_snapshot(persisted.clone()))
    {
        save_locked(directory, persisted)?;
    }
    let mut implicit = load_implicit(directory)?;
    if !implicit["webdavAutoSync"].is_boolean() {
        implicit["webdavAutoSync"] = before["implicitData"]["webdavAutoSync"].clone();
        atomic_json(&root.join("implicitData.json"), &implicit)?;
        data["implicitData"] = implicit;
    }
    Ok(json!({"data":data,"changed":changed,"rejected":rejected}).to_string())
}

fn load_implicit(directory: &str) -> Result<Value> {
    let value = read_optional(&Path::new(directory).join("implicitData.json"))?
        .unwrap_or_else(|| json!({}));
    ensure!(value.is_object(), "Invalid implicit data");
    Ok(value)
}

pub fn edit_implicit(directory: &str, changes: serde_json::Map<String, Value>) -> Result<String> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    if let Some(value) = changes.get("webdavAutoSync") {
        ensure!(
            value.is_null() || value.is_boolean(),
            "Invalid automatic WebDAV setting"
        );
    }
    let mut data = load_implicit(directory)?;
    data.as_object_mut().unwrap().extend(changes);
    atomic_json(&Path::new(directory).join("implicitData.json"), &data)?;
    Ok(data.to_string())
}

pub fn merge(mut current: Value, incoming: Value) -> Result<Value> {
    let excluded = excluded(&current["settings"]);
    let settings = current["settings"]
        .as_object_mut()
        .context("Invalid local settings")?;
    if let Some(incoming) = incoming["settings"].as_object() {
        for (key, value) in incoming {
            if !DEVICE_ONLY.contains(&key.as_str())
                && (key == "dataVersion" || !excluded.contains(key))
            {
                if let Some(value) = crate::settings_edits::normalized_value(key, value) {
                    settings.insert(key.clone(), value);
                }
            }
        }
    }
    current["settings"] = crate::settings_edits::normalize(&current["settings"]);
    if let Some(history) = incoming["searchHistory"].as_array() {
        current["searchHistory"] = history
            .iter()
            .filter(|value| value.is_string())
            .take(50)
            .cloned()
            .collect::<Vec<_>>()
            .into();
    }
    Ok(current)
}

pub fn search_history(
    mut history: Vec<String>,
    keyword: Option<String>,
    remove: bool,
) -> Vec<String> {
    let Some(keyword) = keyword else {
        return Vec::new();
    };
    history.retain(|item| item != &keyword);
    if !remove {
        history.insert(0, keyword);
        history.truncate(50);
    }
    history
}

pub fn reader_setting<'a>(settings: &'a Value, comic_key: Option<&str>, key: &str) -> &'a Value {
    if let Some(comic) = comic_key {
        let values = &settings["comicSpecificSettings"][comic];
        if values["enabled"] == true && !values[key].is_null() {
            return &values[key];
        }
    }
    if let Some(device) = settings["deviceId"].as_str().filter(|id| !id.is_empty()) {
        let values = &settings["deviceSpecificSettings"][device];
        if values["enabled"] == true && !values[key].is_null() {
            return &values[key];
        }
    }
    &settings[key]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appearance_defaults_and_saved_choices() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let initial = load(directory)?;
        assert_eq!(initial["settings"]["color"], "blue");
        assert_eq!(initial["settings"]["colorStyle"], "vivid");
        assert_eq!(initial["settings"]["pureBlack"], false);

        for (color, style) in [
            ("system", "vivid"),
            ("yellow", "tinted"),
            ("gray", "soft"),
            ("green", "monochrome"),
        ] {
            let settings = json!({"color": color, "colorStyle": style, "pureBlack": true});
            save(
                directory,
                json!({"settings": settings, "searchHistory": []}),
            )?;
            let saved = load(directory)?;
            for key in ["color", "colorStyle", "pureBlack"] {
                assert_eq!(saved["settings"][key], settings[key]);
            }
        }
        Ok(())
    }

    #[test]
    fn persisted_settings_and_sync_exclusions() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let loaded = load(directory)?;
        assert!(!loaded["settings"]["deviceId"].as_str().unwrap().is_empty());
        let local = json!({"settings":{"proxy":"local","deviceId":"device","theme_mode":"dark","disableSyncFields":"language, color","language":"zh-CN"},"searchHistory":["one"]});
        save(directory, local.clone())?;
        save(directory, local.clone())?;
        let sync = read_optional(&temp.path().join("syncdata.json"))?.unwrap();
        for key in ["language", "proxy", "deviceId", "disableSyncFields"] {
            assert!(
                sync["settings"].get(key).is_none(),
                "{key} must not be uploaded"
            );
        }
        assert_eq!(sync["settings"]["theme_mode"], "dark");
        let result = merge(
            local,
            json!({"settings":{"proxy":"remote","deviceId":"other","language":"en-US","theme_mode":"light"},"searchHistory":["two"]}),
        )?;
        assert_eq!(result["settings"]["proxy"], "local");
        assert_eq!(result["settings"]["language"], "zh-CN");
        assert_eq!(result["settings"]["theme_mode"], "light");
        assert_eq!(load(directory)?["settings"]["deviceId"], "device");
        Ok(())
    }

    #[test]
    fn legacy_settings_keep_valid_list_items_and_dns_entries() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        atomic_json(
            &temp.path().join("appdata.json"),
            &json!({
                "settings": {
                    "blockedWords": ["keep", 123],
                    "dnsOverrides": {"valid.example": "127.0.0.1", "": ""},
                    "downloadThreads": "wrong type",
                    "legacyOption": true
                },
                "searchHistory": ["valid", null]
            }),
        )?;
        let loaded = load(directory)?;
        assert_eq!(loaded["settings"]["blockedWords"], json!(["keep"]));
        assert_eq!(
            loaded["settings"]["dnsOverrides"],
            json!({"valid.example": "127.0.0.1"})
        );
        assert_eq!(loaded["settings"]["downloadThreads"], 5);
        assert_eq!(loaded["settings"]["legacyOption"], true);
        assert_eq!(loaded["searchHistory"], json!(["valid"]));
        Ok(())
    }

    #[test]
    fn multiple_source_list_repositories_migrate_and_normalize() -> Result<()> {
        let legacy = crate::settings_edits::normalize(&json!({
            "comicSourceListUrl": "https://legacy.example/index.json"
        }));
        assert_eq!(
            legacy["comicSourceListUrls"],
            json!(["https://legacy.example/index.json"])
        );
        assert_eq!(
            legacy["comicSourceListUrl"],
            "https://legacy.example/index.json"
        );

        let multiple = crate::settings_edits::normalize(&json!({
            "comicSourceListUrl": "https://old.example/index.json",
            "comicSourceListUrls": [
                "https://one.example/index.json",
                "invalid",
                "https://one.example/index.json",
                "https://two.example/index.json"
            ]
        }));
        assert_eq!(
            multiple["comicSourceListUrls"],
            json!([
                "https://one.example/index.json",
                "https://two.example/index.json"
            ])
        );
        assert_eq!(
            multiple["comicSourceListUrl"],
            "https://one.example/index.json"
        );

        let cleared = crate::settings_edits::normalize(&json!({
            "comicSourceListUrl": "",
            "comicSourceListUrls": []
        }));
        assert_eq!(cleared["comicSourceListUrls"], json!([]));
        assert_eq!(cleared["comicSourceListUrl"], "");

        let retired = crate::settings_edits::normalize(&json!({
            "comicSourceListUrl": "https://git.nyne.dev/index.json"
        }));
        assert_eq!(
            retired["comicSourceListUrls"][0],
            crate::settings_edits::DEFAULTS["comicSourceListUrl"]
        );
        Ok(())
    }

    #[test]
    fn source_list_url_edits_add_remove_and_keep_legacy_value() -> Result<()> {
        let mut data = json!({
            "settings": crate::settings_edits::normalize(&json!({
                "comicSourceListUrls": []
            })),
            "searchHistory": []
        });
        let edits: Vec<crate::settings_edits::Edit> = serde_json::from_value(json!([
            {"scope":"global","key":"comicSourceListUrls","change":{"action":"add","value":"https://one.example/index.json"}},
            {"scope":"global","key":"comicSourceListUrls","change":{"action":"add","value":"https://two.example/index.json"}},
            {"scope":"global","key":"comicSourceListUrls","change":{"action":"add","value":"https://one.example/index.json"}},
            {"scope":"global","key":"comicSourceListUrls","change":{"action":"add","value":"not a url"}}
        ]))?;
        let rejected = crate::settings_edits::apply(&mut data, edits, false)?;
        assert_eq!(rejected.len(), 1);
        assert_eq!(
            data["settings"]["comicSourceListUrls"],
            json!([
                "https://one.example/index.json",
                "https://two.example/index.json"
            ])
        );
        assert_eq!(
            data["settings"]["comicSourceListUrl"],
            "https://one.example/index.json"
        );

        let edits: Vec<crate::settings_edits::Edit> = vec![serde_json::from_value(json!({
            "scope":"global",
            "key":"comicSourceListUrls",
            "change":{"action":"remove","value":"https://one.example/index.json"}
        }))?];
        crate::settings_edits::apply(&mut data, edits, true)?;
        assert_eq!(
            data["settings"]["comicSourceListUrls"],
            json!(["https://two.example/index.json"])
        );
        assert_eq!(
            data["settings"]["comicSourceListUrl"],
            "https://two.example/index.json"
        );
        Ok(())
    }

    #[test]
    fn home_layout_survives_edits_reload_and_sync() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        assert_eq!(load(directory)?["settings"]["homeLayout"], json!({}));
        let layout = json!({
            "order": ["folder:待读", "images", "random", "history"],
            "hidden": ["history"],
            "compact": true,
            "folders": {"folder:待读": "待读"}
        });
        let update = |previous: Value, next: Value| {
            serde_json::from_value(json!([{
                "scope": "global", "key": "homeLayout",
                "change": {"action": "replace", "previous": previous, "value": next}
            }]))
        };
        let edited: Value =
            serde_json::from_str(&edit(directory, update(json!({}), layout.clone())?)?)?;
        assert_eq!(edited["rejected"], json!([]));
        assert_eq!(load(directory)?["settings"]["homeLayout"], layout);
        let snapshot = read_optional(&temp.path().join("syncdata.json"))?.unwrap();
        let restored = merge(json!({"settings": {}}), snapshot)?;
        assert_eq!(restored["settings"]["homeLayout"], layout);
        // A stale form must not silently overwrite a newer configuration.
        let result: Value = serde_json::from_str(&edit(
            directory,
            update(json!({}), json!({"compact": false}))?,
        )?)?;
        assert_eq!(result["rejected"].as_array().unwrap().len(), 1);
        assert_eq!(load(directory)?["settings"]["homeLayout"], layout);
        Ok(())
    }

    #[test]
    fn home_layout_restores_valid_parts_of_older_backups() -> Result<()> {
        let remote_layout = json!({
            "order": ["history", "history", 2, "", "readLater", "folder:Missing", "folder:A"],
            "hidden": ["folder:A", "folder:A", false],
            "folders": {"folder:A": "A", "folder:B": "A", "folder:": ""},
            "compact": "invalid"
        });
        assert!(!crate::settings_edits::valid("homeLayout", &remote_layout));
        let current = json!({"settings": {"homeLayout": {"compact": true}}});
        let merged = merge(
            current.clone(),
            json!({"settings": {"homeLayout": remote_layout}}),
        )?;
        assert_eq!(
            merged["settings"]["homeLayout"],
            json!({
                "order": ["history", "readLater", "folder:A"],
                "hidden": ["folder:A"],
                "folders": {"folder:A": "A"}
            })
        );
        for old in [json!({}), json!({"homeLayout": false})] {
            assert_eq!(
                merge(current.clone(), json!({"settings": old}))?["settings"]["homeLayout"],
                current["settings"]["homeLayout"]
            );
        }
        Ok(())
    }

    #[test]
    fn spread_settings_persist_per_chapter_and_respect_reader_scopes() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let mode = "readerTwoPageSpread";
        let rules = "readerSpreadOverrides";
        let first = json!(["s", "comic", "章@1"]).to_string();
        let second = json!(["s", "comic", "章@2"]).to_string();
        let save = |changes: Value| -> Result<Value> {
            Ok(serde_json::from_str(&edit(
                directory,
                serde_json::from_value(changes)?,
            )?)?)
        };
        let change = |owner: &str, previous: Value, pages: Value| json!({"scope": "spread", "owner": owner, "previous": previous, "pages": pages});
        let pinned = json!({"0":"page","1":"pair"});
        assert_eq!(load(directory)?["settings"][mode], false);
        save(json!([
            {"scope":"global","key":mode,"change":{"action":"set","value":true}},
            {"scope":"device","edit":{"key":"enabled","value":true}},
            {"scope":"device","edit":{"key":mode,"value":false}},
            {"scope":"comic","owner":"comic@s","edit":{"key":"enabled","value":true}},
            {"scope":"comic","owner":"comic@s","edit":{"key":mode,"value":true}},
            change(&first, Value::Null, pinned.clone())
        ]))?;
        save(json!([change(&second, Value::Null, json!({"3":"spread"}))]))?;
        let saved = load(directory)?;
        assert_eq!(
            reader_setting(&saved["settings"], Some("comic@s"), mode),
            true
        );
        assert_eq!(
            reader_setting(&saved["settings"], Some("other@s"), mode),
            false
        );
        assert_eq!(saved["settings"][rules][&first], pinned);
        assert_eq!(saved["settings"][rules][&second], json!({"3":"spread"}));
        let snapshot = sync_snapshot(saved.clone());
        assert_eq!(
            merge(json!({"settings":{}}), snapshot)?["settings"][rules],
            saved["settings"][rules]
        );

        let conflict = save(json!([change(&first, Value::Null, json!({"0":"spread"}))]))?;
        assert_eq!(conflict["rejected"].as_array().unwrap().len(), 1);
        assert_eq!(load(directory)?["settings"][rules][&first], pinned);
        save(json!([change(&first, pinned, json!({}))]))?;
        let saved = load(directory)?;
        assert!(saved["settings"][rules].get(&first).is_none());
        assert_eq!(saved["settings"][rules][&second], json!({"3":"spread"}));
        let restored = merge(
            saved,
            json!({"settings": {rules: {
                (second.clone()): {"2":"pair","-1":"page","foo":"spread","4":"invalid"},
                "invalidOwner": {"1":"pair"}
            }}}),
        )?;
        assert_eq!(restored["settings"][rules], json!({(second): {"2":"pair"}}));
        Ok(())
    }

    #[test]
    fn reader_edits_resolve_and_reset_in_scope_order() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let result: Value = serde_json::from_str(&edit(
            directory,
            serde_json::from_value(json!([
                {"scope":"global","key":"readerScreenPicNumberForPortrait","change":{"action":"set","value":2}},
                {"scope":"device","edit":{"key":"enabled","value":true}},
                {"scope":"device","edit":{"key":"readerScreenPicNumberForPortrait","value":3}},
                {"scope":"comic","owner":"c@s","edit":{"key":"enabled","value":true}},
                {"scope":"comic","owner":"c@s","edit":{"key":"readerScreenPicNumberForPortrait","value":4}}
            ]))?,
        )?)?;
        let key = "readerScreenPicNumberForPortrait";
        assert_eq!(
            reader_setting(&result["data"]["settings"], Some("c@s"), key),
            4
        );
        assert_eq!(
            reader_setting(&result["data"]["settings"], Some("other"), key),
            3
        );
        edit(
            directory,
            serde_json::from_value(json!([
                {"scope":"comic","owner":"c@s"}, {"scope":"device"}
            ]))?,
        )?;
        assert_eq!(
            reader_setting(&load(directory)?["settings"], Some("c@s"), key),
            2
        );
        assert_eq!(
            load(directory)?["settings"]["deviceId"],
            result["data"]["settings"]["deviceId"]
        );
        Ok(())
    }

    #[test]
    fn reader_precedence_and_search_limit() {
        let settings = json!({"x":1,"deviceId":"d","deviceSpecificSettings":{"d":{"enabled":true,"x":2}},"comicSpecificSettings":{"c@s":{"enabled":true,"x":3}}});
        assert_eq!(reader_setting(&settings, Some("c@s"), "x"), 3);
        assert_eq!(reader_setting(&settings, Some("other"), "x"), 2);
        let history = search_history(
            (0..60).map(|i| i.to_string()).collect(),
            Some("10".into()),
            false,
        );
        assert_eq!(history.len(), 50);
        assert_eq!(history[0], "10");
        assert_eq!(history.iter().filter(|s| *s == "10").count(), 1);
    }
}
