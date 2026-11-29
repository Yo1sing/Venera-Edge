use crate::atomic_file::write_json as atomic_json;
use anyhow::{ensure, Context, Result};
use serde_json::{json, Map, Value};
use std::{collections::HashSet, fs, path::Path, sync::Mutex};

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
    "readerOrientationBehavior",
];
const READER_SCOPES: [&str; 2] = ["comicSpecificSettings", "deviceSpecificSettings"];
const PAGE_FLASH: &str = "flashWhiteScreenOnPageTurn";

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

fn read_app_data(directory: &str) -> Result<Value> {
    Ok(read_optional(&Path::new(directory).join("appdata.json"))?.unwrap_or(Value::Null))
}

pub(crate) fn load_global_settings(directory: &str) -> Result<Value> {
    Ok(crate::settings_edits::normalize(
        &read_app_data(directory)?["settings"],
    ))
}

pub fn load(directory: &str) -> Result<Value> {
    let data = read_app_data(directory)?;
    let mut settings = crate::settings_edits::normalize(&data["settings"]);
    if settings["deviceId"].as_str().unwrap_or_default().is_empty() {
        settings["deviceId"] = uuid::Uuid::new_v4().to_string().into();
    }
    let history = crate::search_history::keywords(&data["searchHistory"]);
    let records = crate::search_history::records(&data["searchRecords"]);
    let mut implicit = load_implicit(directory)?;
    if !implicit["webdavAutoSync"].is_boolean() {
        implicit["webdavAutoSync"] = json!(settings["webdav"]
            .as_array()
            .is_some_and(|settings| !settings.is_empty()));
    }
    Ok(
        json!({ "settings":settings, "searchHistory": history, "searchRecords": records, "implicitData": implicit }),
    )
}

fn excluded(settings: &Value) -> HashSet<String> {
    let mut fields: HashSet<_> = settings["disableSyncFields"]
        .as_str()
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "dataVersion")
        .chain(DEVICE_ONLY.iter().copied())
        .map(str::to_owned)
        .collect();
    if fields.contains("color") {
        fields.insert("customThemeColor".to_owned());
    }
    if [
        "comicSourceLibraries",
        "comicSourceListUrl",
        "comicSourceListUrls",
    ]
    .iter()
    .any(|key| fields.contains(*key))
    {
        fields.extend(
            [
                "comicSourceLibraries",
                "comicSourceListUrl",
                "comicSourceListUrls",
                "comicSourceProvenance",
            ]
            .map(str::to_owned),
        );
    }
    fields
}

pub fn save(directory: &str, data: Value) -> Result<()> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    save_locked(directory, data)
}

/// Keep source ownership and activation in the same settings-write transaction.
/// The caller holds the storage guard across the (synchronous) script commit.
pub(crate) fn with_source_settings<T>(
    directory: &str,
    edit: impl FnOnce(&mut Value) -> Result<()>,
    commit: impl FnOnce() -> Result<T>,
) -> Result<T> {
    let _guard = WRITES
        .lock()
        .map_err(|_| anyhow::anyhow!("settings lock poisoned"))?;
    let mut previous = load(directory)?;
    previous.as_object_mut().unwrap().remove("implicitData");
    let mut next = previous.clone();
    edit(&mut next["settings"])?;
    if next == previous {
        return commit();
    }
    match save_locked(directory, next).and_then(|_| commit()) {
        Ok(value) => Ok(value),
        Err(error) => {
            save_locked(directory, previous)
                .with_context(|| format!("Restoring source settings after {error}"))?;
            Err(error)
        }
    }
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
        remove_excluded_settings(settings, &exclusions);
    }
    if let Some(data) = data.as_object_mut() {
        data.remove("implicitData");
    }
    data
}

fn remove_excluded_settings(settings: &mut Map<String, Value>, excluded: &HashSet<String>) {
    settings.retain(|key, _| !excluded.contains(key));
    for scope in READER_SCOPES {
        if let Some(records) = settings.get_mut(scope).and_then(Value::as_object_mut) {
            for record in records.values_mut().filter_map(Value::as_object_mut) {
                record.retain(|key, _| !excluded.contains(key));
            }
        }
    }
}

fn restore_excluded_overrides(
    incoming: &mut Map<String, Value>,
    local: &Value,
    excluded: &HashSet<String>,
) {
    let Some(local) = local.as_object() else {
        return;
    };
    for (owner, record) in local {
        let Some(fields) = record.as_object() else {
            continue;
        };
        for (key, value) in fields.iter().filter(|(key, _)| excluded.contains(*key)) {
            // A device or comic can have a local override even when the sender
            // has no record for it. Keep its enabled flag in that case.
            let target = incoming.entry(owner).or_insert_with(|| {
                let mut record = json!({});
                if let Some(enabled) = fields.get("enabled") {
                    record["enabled"] = enabled.clone();
                }
                record
            });
            target[key] = value.clone();
        }
    }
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

pub fn merge(mut current: Value, mut incoming: Value) -> Result<Value> {
    let mut excluded = excluded(&current["settings"]);
    let settings = current["settings"]
        .as_object_mut()
        .context("Invalid local settings")?;
    if let Some(incoming) = incoming["settings"].as_object_mut() {
        // A sender that opted out (or predates the preference) sends no flash
        // setting. Replacing its scoped maps must not erase local preferences.
        if !incoming.contains_key(PAGE_FLASH) {
            excluded.insert(PAGE_FLASH.to_owned());
        }
        remove_excluded_settings(incoming, &excluded);
        if !incoming
            .get("comicSourceLibraries")
            .is_some_and(Value::is_array)
            && (incoming
                .get("comicSourceListUrls")
                .is_some_and(Value::is_array)
                || incoming
                    .get("comicSourceListUrl")
                    .is_some_and(Value::is_string))
        {
            let legacy = json!({"comicSourceListUrl":incoming.get("comicSourceListUrl"),
                "comicSourceListUrls":incoming.get("comicSourceListUrls")});
            let libraries =
                crate::settings_edits::legacy_libraries(&legacy, &settings["comicSourceLibraries"]);
            incoming.insert("comicSourceLibraries".into(), libraries);
        }
        for (key, value) in incoming.iter() {
            if let Some(mut value) = crate::settings_edits::normalized_value(key, value) {
                if READER_SCOPES.contains(&key.as_str()) {
                    if let (Some(records), Some(local)) = (value.as_object_mut(), settings.get(key))
                    {
                        restore_excluded_overrides(records, local, &excluded);
                    }
                }
                settings.insert(key.clone(), value);
            }
        }
    }
    current["settings"] = crate::settings_edits::normalize(&current["settings"]);
    if incoming["searchHistory"].is_array() {
        current["searchHistory"] =
            json!(crate::search_history::keywords(&incoming["searchHistory"]));
    }
    // Legacy snapshots have no detailed records. An explicitly empty list
    // from a newer client, however, represents a cleared history.
    if incoming["searchRecords"].is_array() {
        current["searchRecords"] =
            json!(crate::search_history::records(&incoming["searchRecords"]));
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
        assert_eq!(initial["settings"]["customThemeColor"], 0xff2196f3_u32);
        assert_eq!(initial["settings"]["colorStyle"], "vivid");
        assert_eq!(initial["settings"]["pureBlack"], false);

        for (color, style) in [
            ("system", "vivid"),
            ("yellow", "tinted"),
            ("gray", "soft"),
            ("green", "monochrome"),
            ("deepPurple", "vivid"),
            ("blueGrey", "soft"),
            ("custom", "tinted"),
        ] {
            let settings = json!({"color": color, "customThemeColor": 0xff012345_u32, "colorStyle": style, "pureBlack": true});
            save(
                directory,
                json!({"settings": settings, "searchHistory": []}),
            )?;
            let saved = load(directory)?;
            for key in ["color", "customThemeColor", "colorStyle", "pureBlack"] {
                assert_eq!(saved["settings"][key], settings[key]);
            }
        }
        for invalid in [
            json!(-1),
            json!(0x100000000_u64),
            json!("#abcdef"),
            json!(1.5),
        ] {
            assert!(!crate::settings_edits::valid("customThemeColor", &invalid));
            let restored = merge(
                initial.clone(),
                json!({"settings": {"customThemeColor": invalid}}),
            )?;
            assert_eq!(restored["settings"]["customThemeColor"], 0xff2196f3_u32);
        }
        Ok(())
    }

    #[test]
    fn comic_text_and_cache_retention_settings_survive_restore() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let initial = load(directory)?;
        assert_eq!(initial["settings"]["convertTraditionalToSimplified"], false);
        assert_eq!(initial["settings"]["cacheRetentionDays"], 7);

        for days in [1, 3, 7, 30, 0] {
            let edits = json!([
                {"scope":"global","key":"cacheRetentionDays","change":{"action":"set","value":days}},
                {"scope":"global","key":"convertTraditionalToSimplified","change":{"action":"set","value":true}}
            ]);
            edit(directory, serde_json::from_value(edits)?)?;
            let saved = load(directory)?;
            assert_eq!(saved["settings"]["cacheRetentionDays"], days);
            assert_eq!(saved["settings"]["convertTraditionalToSimplified"], true);
            let restored = merge(initial.clone(), sync_snapshot(saved))?;
            assert_eq!(restored["settings"]["cacheRetentionDays"], days);
            assert_eq!(restored["settings"]["convertTraditionalToSimplified"], true);
        }
        let saved = load(directory)?;
        for invalid in [json!(-1), json!(2), json!(7.5), json!("7")] {
            let incoming = json!({"settings":{
                "cacheRetentionDays":invalid, "convertTraditionalToSimplified":"false"
            }});
            let merged = merge(saved.clone(), incoming)?;
            assert_eq!(merged["settings"]["cacheRetentionDays"], 0);
            assert_eq!(merged["settings"]["convertTraditionalToSimplified"], true);
        }
        Ok(())
    }

    #[test]
    fn persisted_settings_and_sync_exclusions() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let loaded = load(directory)?;
        assert!(!loaded["settings"]["deviceId"].as_str().unwrap().is_empty());
        let local = json!({"settings":{"proxy":"local","deviceId":"device","theme_mode":"dark","disableSyncFields":"language, color","language":"zh-CN","color":"custom","customThemeColor":0xff123456_u32},"searchHistory":["one"]});
        save(directory, local.clone())?;
        save(directory, local.clone())?;
        let sync = read_optional(&temp.path().join("syncdata.json"))?.unwrap();
        for key in [
            "language",
            "proxy",
            "deviceId",
            "disableSyncFields",
            "color",
            "customThemeColor",
        ] {
            assert!(
                sync["settings"].get(key).is_none(),
                "{key} must not be uploaded"
            );
        }
        assert_eq!(sync["settings"]["theme_mode"], "dark");
        let result = merge(
            local,
            json!({"settings":{"proxy":"remote","deviceId":"other","language":"en-US","theme_mode":"light","color":"system","customThemeColor":0xff654321_u32},"searchHistory":["two"]}),
        )?;
        assert_eq!(result["settings"]["proxy"], "local");
        assert_eq!(result["settings"]["language"], "zh-CN");
        assert_eq!(result["settings"]["color"], "custom");
        assert_eq!(result["settings"]["customThemeColor"], 0xff123456_u32);
        assert_eq!(result["settings"]["theme_mode"], "light");
        assert_eq!(load(directory)?["settings"]["deviceId"], "device");
        Ok(())
    }

    #[test]
    fn reader_appearance_edits_validate_and_reload_in_each_scope() -> Result<()> {
        let root = tempfile::tempdir()?;
        let directory = root.path().to_str().unwrap();
        let write = |changes: Value| -> Result<Value> {
            Ok(serde_json::from_str(&edit(
                directory,
                serde_json::from_value(changes)?,
            )?)?)
        };
        let changes = json!([
            {"scope":"global","key":"readerBackground","change":{"action":"set","value":"sepia"}},
            {"scope":"global","key":"readerOrientationBehavior","change":{"action":"set","value":"rememberPerComic"}},
            {"scope":"device","edit":{"key":"enabled","value":true}},
            {"scope":"device","edit":{"key":"readerNightMode","value":"warm"}},
            {"scope":"device","edit":{"key":"readerNightModeIntensity","value":0.8}},
            {"scope":"comic","owner":"book@source","edit":{"key":"enabled","value":true}},
            {"scope":"comic","owner":"book@source","edit":{"key":"readerNightMode","value":"red"}},
            {"scope":"comic","owner":"book@source","edit":{"key":"readerPageMarginEnabled","value":true}},
            {"scope":"comic","owner":"book@source","edit":{"key":"readerPageMarginPercent","value":39.9}},
            {"scope":"comic","owner":"book@source","edit":{"key":PAGE_FLASH,"value":true}}
        ]);
        assert_eq!(write(changes)?["rejected"], json!([]));
        let book = Some("book@source");
        let s = &load(directory)?["settings"];
        assert_eq!(reader_setting(s, book, "readerBackground"), "sepia");
        assert_eq!(reader_setting(s, None, "readerNightMode"), "warm");
        assert_eq!(reader_setting(s, book, "readerNightMode"), "red");
        assert_eq!(reader_setting(s, book, "readerNightModeIntensity"), 0.8);
        assert_eq!(reader_setting(s, None, "readerPageMarginPercent"), 19.3);
        assert_eq!(reader_setting(s, book, "readerPageMarginEnabled"), true);
        assert_eq!(reader_setting(s, book, "readerPageMarginPercent"), 39.9);
        assert_eq!(reader_setting(s, book, PAGE_FLASH), true);
        assert_eq!(reader_setting(s, None, PAGE_FLASH), false);
        assert_eq!(s["readerOrientationBehavior"], "rememberPerComic");

        let invalid = write(json!([
            {"scope":"global","key":"readerPageMarginPercent","change":{"action":"set","value":40.1}},
            {"scope":"device","edit":{"key":"readerNightModeIntensity","value":-1}},
            {"scope":"device","edit":{"key":"readerNightMode","value":"blue"}},
            {"scope":"comic","owner":"book@source","edit":{"key":"readerBackground","value":"invalid"}},
            {"scope":"comic","owner":"book@source","edit":{"key":"readerOrientationBehavior","value":"sessionOnly"}},
            {"scope":"global","key":"readerOrientationBehavior","change":{"action":"set","value":"portrait"}}
        ]))?;
        assert_eq!(invalid["rejected"].as_array().unwrap().len(), 6);
        assert_eq!(&load(directory)?["settings"], s);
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
    fn chapter_orders_persist_independently_and_filter_invalid_synced_values() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let directory = temp.path().to_str().unwrap();
        let display = "comicChapterOrder";
        let reading = "comicChapterReadingOrder";
        let hidden = "hideDuplicateChapters";
        for change in [
            json!({"scope":"chapterOrder","owner":"a@s","order":"titleAscending","reading":false}),
            json!({"scope":"chapterOrder","owner":"b@s","order":"reverse","reading":false}),
            json!({"scope":"chapterOrder","owner":"a@s","order":"automatic","reading":true}),
            json!({"scope":"comic","owner":"a@s","edit":{"key":"enabled","value":true}}),
            json!({"scope":"comic","owner":"a@s","edit":{"key":hidden,"value":false}}),
        ] {
            edit(directory, serde_json::from_value(json!([change]))?)?;
        }
        let saved = load(directory)?;
        let settings = &saved["settings"];
        assert_eq!(
            settings[display],
            json!({"a@s":"titleAscending","b@s":"reverse"})
        );
        assert_eq!(settings[reading], json!({"a@s":"automatic"}));
        assert_eq!(reader_setting(settings, Some("a@s"), hidden), false);
        assert_eq!(reader_setting(settings, Some("b@s"), hidden), true);
        let restored = merge(json!({"settings":{}}), sync_snapshot(saved.clone()))?;
        assert_eq!(restored["settings"][display], settings[display]);
        assert_eq!(restored["settings"][reading], settings[reading]);
        let restored = merge(
            saved,
            json!({"settings":{ reading:{"a@s":"reverse","b@s":"titleAscending","":"source"} }}),
        )?;
        assert_eq!(restored["settings"][reading], json!({"a@s":"reverse"}));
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
