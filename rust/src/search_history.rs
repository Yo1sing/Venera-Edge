use anyhow::{ensure, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashSet;

const LIMIT: usize = 50;
const MAX_PAGE: u32 = 1_000_000;

// Prime counts Dart string lengths in UTF-16 code units.
fn fits(text: &str, limit: usize) -> bool {
    text.len() <= limit || text.encode_utf16().take(limit + 1).count() <= limit
}

fn valid_keyword(text: &str) -> bool {
    !text.trim().is_empty() && fits(text, 4096)
}

pub(crate) fn keywords(value: &Value) -> Vec<&str> {
    let mut seen = HashSet::new();
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter(|word| valid_keyword(word) && seen.insert(*word))
        .take(LIMIT)
        .collect()
}

#[derive(Deserialize, Serialize)]
pub(crate) struct Record {
    keyword: String,
    source: String,
    name: String,
    options: Vec<String>,
    labels: Vec<String>,
    schema: String,
    page: u32,
}

impl Record {
    fn decode(value: &Value) -> Option<Self> {
        let mut record = Self::deserialize(value).ok()?;
        let valid_list = |list: &[String]| list.len() <= 64 && list.iter().all(|s| fits(s, 4096));
        if !valid_keyword(&record.keyword)
            || !fits(&record.source, 512)
            || !fits(&record.name, 512)
            || !fits(&record.schema, 65536)
            || !valid_list(&record.options)
            || !valid_list(&record.labels)
            || !(1..=MAX_PAGE).contains(&record.page)
        {
            return None;
        }
        if record.source.is_empty() {
            record.page = 1; // Aggregate search has no shared result page.
        }
        Some(record)
    }

    fn identity(&self) -> (&str, &str, &[String]) {
        (&self.keyword, &self.source, &self.options)
    }
}

pub(crate) fn records(value: &Value) -> Vec<Record> {
    let mut records = Vec::<Record>::new();
    for record in value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Record::decode)
    {
        if !records
            .iter()
            .any(|item| item.identity() == record.identity())
        {
            records.push(record);
            if records.len() == LIMIT {
                break;
            }
        }
    }
    records
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum RecordEdit {
    Remember { entry: Value },
    Page { identity: String, page: u32 },
    Remove { identity: String },
}

pub(crate) fn edit_keyword(data: &mut Value, keyword: Option<String>, remove: bool) -> Result<()> {
    if let Some(word) = &keyword {
        ensure!(valid_keyword(word), "Invalid search keyword");
    }
    let history = serde_json::from_value(data["searchHistory"].clone())?;
    if keyword.is_none() {
        data["searchRecords"] = json!([]);
    } else if remove {
        if let Some(records) = data["searchRecords"].as_array_mut() {
            records.retain(|entry| entry["keyword"].as_str() != keyword.as_deref());
        }
    }
    data["searchHistory"] = json!(crate::settings::search_history(history, keyword, remove));
    Ok(())
}

pub(crate) fn edit_record(data: &mut Value, edit: RecordEdit) -> Result<()> {
    let mut entries = records(&data["searchRecords"]);
    match edit {
        RecordEdit::Remember { entry } => {
            let record = Record::decode(&entry).context("Invalid search record")?;
            entries.retain(|item| item.identity() != record.identity());
            edit_keyword(data, Some(record.keyword.clone()), false)?;
            entries.insert(0, record);
            entries.truncate(LIMIT);
        }
        RecordEdit::Page { ref identity, .. } | RecordEdit::Remove { ref identity } => {
            let (word, source, options): (String, String, Vec<String>) =
                serde_json::from_str(identity).context("Invalid search record identity")?;
            let index = entries
                .iter()
                .position(|entry| entry.identity() == (&word, &source, &options));
            let Some(index) = index else { return Ok(()) };
            if let RecordEdit::Page { page, .. } = edit {
                ensure!((1..=MAX_PAGE).contains(&page), "Invalid search result page");
                entries[index].page = if source.is_empty() { 1 } else { page };
            } else {
                entries.remove(index);
                if !entries.iter().any(|entry| entry.keyword == word) {
                    edit_keyword(data, Some(word), true)?;
                }
            }
        }
    }
    data["searchRecords"] = json!(entries);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(source: &str, option: &str, page: u32) -> Value {
        json!({"keyword":"漫画","source":source,"name":"名称","options":[option],
            "labels":["Sort"],"schema":"select","page":page})
    }

    fn remember(entry: Value) -> Value {
        json!({"scope":"searchRecord","action":"remember","entry":entry})
    }

    fn apply(data: &mut Value, edits: Value) -> Result<()> {
        crate::settings_edits::apply(data, serde_json::from_value(edits)?, true)?;
        Ok(())
    }

    #[test]
    fn identities_and_keyword_history_are_independent() -> Result<()> {
        let mut data = json!({"searchHistory":["legacy"]});
        let source = "源@\\\"";
        let key = json!(["漫画", source, ["a"]]).to_string();
        let update = json!({"scope":"searchRecord","action":"page","identity":key,"page":7});
        apply(
            &mut data,
            json!([
                remember(record(source, "a", 2)),
                remember(record(source, "b", 3)),
                remember(record("other", "a", 2)),
                remember(record("", "a", 10)),
                update
            ]),
        )?;
        assert_eq!(data["searchHistory"], json!(["漫画", "legacy"]));
        assert_eq!(data["searchRecords"][3]["page"], 7);
        assert_eq!(data["searchRecords"][0]["page"], 1);
        apply(
            &mut data,
            json!([{"scope":"searchRecord","action":"remove","identity":key}, update]),
        )?;
        assert_eq!(data["searchRecords"].as_array().unwrap().len(), 3);
        assert_eq!(data["searchHistory"], json!(["漫画", "legacy"]));

        let many = (0..55)
            .map(|n| remember(record("same", &n.to_string(), 1)))
            .collect::<Vec<_>>();
        apply(&mut data, json!(many))?;
        assert_eq!(data["searchRecords"].as_array().unwrap().len(), LIMIT);
        assert_eq!(data["searchRecords"][49]["options"], json!(["5"]));
        assert_eq!(data["searchHistory"], json!(["漫画", "legacy"]));
        apply(
            &mut data,
            json!([{"scope":"search","keyword":"漫画","remove":true}]),
        )?;
        assert_eq!(data["searchRecords"], json!([]));
        assert_eq!(data["searchHistory"], json!(["legacy"]));
        apply(
            &mut data,
            json!([remember(record("other","a",1)),{"scope":"search","keyword":null,"remove":false}]),
        )?;
        assert_eq!(data["searchHistory"], json!([]));
        assert_eq!(data["searchRecords"], json!([]));
        Ok(())
    }

    #[test]
    fn edits_and_legacy_backups_round_trip_on_disk() -> Result<()> {
        let local = tempfile::tempdir()?;
        let other = tempfile::tempdir()?;
        let cache = tempfile::tempdir()?;
        let directory = local.path().to_str().unwrap();
        let peer = other.path().to_str().unwrap();
        let cache = cache.path().to_str().unwrap();
        crate::settings::edit(
            directory,
            serde_json::from_value(json!([remember(record("a", "sort", 4))]))?,
        )?;
        let imported_record = json!([record("a", "sort", 4)]);
        assert_eq!(
            crate::settings::load(directory)?["searchRecords"],
            imported_record
        );
        let restore = |from: &str, to: &str| -> Result<()> {
            let backup = crate::backup::export(from, cache, true)?;
            crate::backup::prepare(&backup, cache, None)?
                .unwrap()
                .apply_checked(to, None)?;
            Ok(())
        };
        restore(directory, peer)?;
        let restored = crate::settings::load(peer)?;
        assert_eq!(restored["searchRecords"], imported_record);
        assert_eq!(restored["searchHistory"], json!(["漫画"]));

        crate::settings::save(
            directory,
            json!({"settings":{},"searchHistory":["old",34,"old"]}),
        )?;
        restore(directory, peer)?;
        let legacy = crate::settings::load(peer)?;
        assert_eq!(legacy["searchRecords"], imported_record);
        assert_eq!(legacy["searchHistory"], json!(["old"]));

        let filtered = crate::settings::merge(
            legacy,
            json!({"searchRecords":[
                {"keyword": "broken"}, record("b","x",1), record("b","x",8),
                record("b","y",MAX_PAGE+1), record("","",8)
            ]}),
        )?;
        assert_eq!(
            filtered["searchRecords"],
            json!([record("b", "x", 1), record("", "", 1)])
        );
        assert_eq!(
            crate::settings::merge(filtered, json!({"searchRecords":[]}))?["searchRecords"],
            json!([])
        );
        Ok(())
    }
}
