use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use url::Url;

const LIBRARIES: &str = "comicSourceLibraries";
const PROVENANCE: &str = "comicSourceProvenance";

fn catalog_url(text: &str) -> Option<Url> {
    let url = Url::parse(text.trim()).ok()?;
    (matches!(url.scheme(), "http" | "https") && url.has_host()).then_some(url)
}

fn canonical(url: &Url) -> String {
    let mut url = url.clone();
    let path = url.path().trim_end_matches('/').to_owned();
    url.set_path(&path);
    url.to_string()
}

fn default_name(url: &Url) -> String {
    let host = url.host_str().unwrap_or_default();
    match url.path_segments().and_then(|mut segments| {
        segments.rfind(|s| !s.is_empty() && !s.to_ascii_lowercase().ends_with(".json"))
    }) {
        Some(folder) => format!("{host}/{folder}"),
        None => host.to_owned(),
    }
}

fn allocate_id(url: &Url, used: &HashSet<String>) -> String {
    let digest = format!("{:x}", md5::compute(canonical(url)));
    if !used.contains(&digest[..12]) {
        return digest[..12].to_owned();
    }
    if !used.contains(&digest) {
        return digest;
    }
    // A former library may still own the URL-derived ID after editing its URL.
    (2..)
        .map(|i| format!("{digest}-{i}"))
        .find(|id| !used.contains(id))
        .unwrap()
}

pub fn normalize(value: &Value) -> Option<Value> {
    let mut seen_urls = HashSet::new();
    let mut ids = HashSet::new();
    let rows = value.as_array()?;
    let mut reserved = rows
        .iter()
        .filter_map(|row| row["id"].as_str().map(str::to_owned))
        .collect();
    let mut output = Vec::new();
    for row in rows {
        let Some(text) = row["url"].as_str().map(str::trim) else {
            continue;
        };
        let Some(url) = catalog_url(text) else {
            continue;
        };
        if seen_urls.contains(&canonical(&url)) {
            continue;
        }
        let id = row["id"]
            .as_str()
            .filter(|s| !s.trim().is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| allocate_id(&url, &reserved));
        if !ids.insert(id.clone()) {
            continue;
        }
        seen_urls.insert(canonical(&url));
        reserved.insert(id.clone());
        let name = row["name"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .unwrap_or_else(|| default_name(&url));
        output.push(json!({"id":id,"url":text,"name":name,"enabled":row["enabled"].as_bool().unwrap_or(true),
            "priority":output.len(),"lastChecked":row["lastChecked"].as_u64()}));
    }
    Some(Value::Array(output))
}

pub fn strings(value: &Value) -> Option<Value> {
    let mut seen = HashSet::new();
    Some(json!(value
        .as_array()?
        .iter()
        .filter_map(Value::as_str)
        .filter(|s| !s.is_empty() && seen.insert(*s))
        .collect::<Vec<_>>()))
}

pub fn provenance(value: &Value) -> Option<Value> {
    let mut output = Map::new();
    for (key, row) in value.as_object()? {
        if key.is_empty() || !row.is_object() {
            continue;
        }
        let mut record = json!({
            "originId":row["originId"].as_str(), "updateLibraryId":row["updateLibraryId"].as_str(),
            "libraryIds":strings(&row["libraryIds"]).unwrap_or_else(|| json!([])),
            "sourceFileName":row["sourceFileName"].as_str()
        });
        if let Some(url) = row["sourceUrl"].as_str() {
            record["sourceUrl"] = json!(url);
        }
        output.insert(key.clone(), record);
    }
    Some(Value::Object(output))
}

// Reuse IDs, names and disabled entries when importing an older client's URL list.
pub fn from_legacy(urls: &Value, existing: &Value) -> Value {
    let existing = existing.as_array().map(Vec::as_slice).unwrap_or_default();
    let mut rows = Vec::new();
    for text in urls
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        let Some(url) = catalog_url(text) else {
            continue;
        };
        let previous = existing.iter().find(|row| {
            row["url"]
                .as_str()
                .and_then(catalog_url)
                .is_some_and(|item| canonical(&item) == canonical(&url))
        });
        rows.push(previous.cloned().unwrap_or_else(|| json!({"url":text})));
    }
    rows.extend(
        existing
            .iter()
            .filter(|row| row["enabled"] == false)
            .cloned(),
    );
    normalize(&Value::Array(rows)).unwrap()
}

pub fn synchronize(settings: &mut Value) {
    let items = settings[LIBRARIES]
        .as_array()
        .expect("normalized source libraries");
    let urls: Vec<_> = items
        .iter()
        .filter(|row| row["enabled"] == true)
        .map(|row| row["url"].clone())
        .collect();
    let ids: HashSet<_> = items
        .iter()
        .filter_map(|row| row["id"].as_str().map(str::to_owned))
        .collect();
    settings["comicSourceListUrl"] = urls.first().cloned().unwrap_or_else(|| json!(""));
    settings["comicSourceListUrls"] = Value::Array(urls);
    if let Some(records) = settings[PROVENANCE].as_object_mut() {
        for entry in records.values_mut() {
            if let Some(list) = entry["libraryIds"].as_array_mut() {
                list.retain(|id| id.as_str().is_some_and(|id| ids.contains(id)));
            }
            for field in ["originId", "updateLibraryId"] {
                if entry[field].as_str().is_some_and(|id| !ids.contains(id)) {
                    entry[field] = Value::Null;
                }
            }
        }
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum LibraryEdit {
    Add {
        name: String,
        url: String,
    },
    Edit {
        id: String,
        name: Option<String>,
        url: Option<String>,
        enabled: Option<bool>,
    },
    Remove {
        id: String,
    },
    Move {
        id: String,
        before: Option<String>,
    },
}

pub fn apply(settings: &mut Value, edit: LibraryEdit) -> Result<()> {
    let mut rows = settings[LIBRARIES]
        .as_array()
        .context("Missing source libraries")?
        .clone();
    let position = |id: &str| {
        rows.iter()
            .position(|row| row["id"] == id)
            .context("Source library no longer exists")
    };
    match edit {
        LibraryEdit::Add { name, url } => {
            let parsed = catalog_url(&url).context("Invalid catalog URL")?;
            ensure!(
                !rows.iter().any(|row| row["url"]
                    .as_str()
                    .and_then(catalog_url)
                    .is_some_and(|u| canonical(&u) == canonical(&parsed))),
                "Duplicate catalog URL"
            );
            rows.push(json!({"name":name,"url":url}));
        }
        LibraryEdit::Edit {
            id,
            name,
            url,
            enabled,
        } => {
            let i = position(&id)?;
            if let Some(url) = url {
                let parsed = catalog_url(&url).context("Invalid catalog URL")?;
                ensure!(
                    !rows.iter().any(|row| row["id"] != id
                        && row["url"]
                            .as_str()
                            .and_then(catalog_url)
                            .is_some_and(|u| canonical(&u) == canonical(&parsed))),
                    "Duplicate catalog URL"
                );
                rows[i]["url"] = json!(url.trim());
            }
            if let Some(name) = name {
                rows[i]["name"] = json!(name.trim());
            }
            if let Some(enabled) = enabled {
                rows[i]["enabled"] = json!(enabled);
            }
        }
        LibraryEdit::Remove { id } => {
            rows.remove(position(&id)?);
        }
        LibraryEdit::Move { id, before } => {
            let i = position(&id)?;
            let row = rows.remove(i);
            let dest = match before {
                None => rows.len(),
                Some(id) => rows
                    .iter()
                    .position(|row| row["id"] == id)
                    .context("Source library order changed")?,
            };
            rows.insert(dest, row);
        }
    }
    settings[LIBRARIES] = normalize(&Value::Array(rows)).unwrap();
    synchronize(settings);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{settings, settings_edits};

    #[test]
    fn legacy_catalogs_keep_order_ids_and_bindings_across_edits_and_restore() -> Result<()> {
        let urls = json!(["https://a.example/one.json", "https://b.example/two.json"]);
        let mut saved = settings_edits::normalize(&json!({"comicSourceListUrls": urls}));
        let first = saved[LIBRARIES][0]["id"].as_str().unwrap().to_owned();
        let second = saved[LIBRARIES][1]["id"].as_str().unwrap().to_owned();
        saved[PROVENANCE] = json!({"test": {"originId":first, "updateLibraryId":first,
            "libraryIds":[first], "sourceFileName":"test.js","sourceUrl":"https://a.example/test.js"}});
        let edit =
            |settings: &mut Value, change: Value| apply(settings, serde_json::from_value(change)?);
        edit(
            &mut saved,
            json!({"action":"edit","id":first,"name":"我的源","enabled":false}),
        )?;
        edit(
            &mut saved,
            json!({"action":"move","id":second,"before":first}),
        )?;
        assert_eq!(saved["comicSourceListUrls"], json!([urls[1]]));
        assert_eq!(saved[PROVENANCE]["test"]["originId"], first);
        let restored = settings::merge(
            json!({"settings":saved}),
            json!({"settings":{"comicSourceListUrls":[urls[1],"https://c.example/new.json"]}}),
        )?;
        let mut saved = restored["settings"].clone();
        assert_eq!(saved[LIBRARIES][2]["id"], first);
        assert_eq!(saved[LIBRARIES][2]["name"], "我的源");
        assert_eq!(saved[LIBRARIES][2]["enabled"], false);
        assert_eq!(saved[LIBRARIES][2]["priority"], 2);
        let unchanged = saved.clone();
        assert!(edit(
            &mut saved,
            json!({"action":"edit","id":first,"url":urls[1]})
        )
        .is_err());
        assert_eq!(saved, unchanged);
        edit(&mut saved, json!({"action":"remove","id":first}))?;
        assert!(saved[PROVENANCE]["test"]["originId"].is_null());
        assert_eq!(saved[PROVENANCE]["test"]["libraryIds"], json!([]));
        Ok(())
    }

    #[test]
    fn failed_script_commit_restores_local_and_sync_settings() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().to_str().unwrap();
        settings::edit(path, vec![])?;
        let before = settings::load(path)?;
        let result: Result<()> = settings::with_source_settings(
            path,
            |values| {
                values["comicSourceOrder"] = json!(["new"]);
                Ok(())
            },
            || anyhow::bail!("failed to replace the script"),
        );
        assert!(result.is_err());
        assert_eq!(settings::load(path)?, before);
        let sync: Value =
            serde_json::from_slice(&std::fs::read(temp.path().join("syncdata.json"))?)?;
        assert_eq!(sync, settings::sync_snapshot(before));
        Ok(())
    }
}
