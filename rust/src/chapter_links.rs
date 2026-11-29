use scraper::{Html, Selector};
use serde_json::{json, Value};
use std::sync::LazyLock;
use url::Url;

static ANCHORS: LazyLock<Selector> = LazyLock::new(|| Selector::parse("a").unwrap());

// Some comic sites use a literal pushHistory URL instead of a normal href.
// Accept only that call with a single string literal.
fn destination(base: &Url, href: &str) -> Option<Option<Url>> {
    let mut href = href.trim();
    if href.is_empty()
        || href == "#"
        || href
            .trim_end_matches(';')
            .eq_ignore_ascii_case("javascript:void(0)")
    {
        return Some(None);
    }
    if let Some((scheme, script)) = href.split_once(':') {
        if scheme.eq_ignore_ascii_case("javascript") {
            let (name, args) = script
                .trim()
                .trim_end_matches(';')
                .trim_end()
                .split_once('(')?;
            if !name.trim().eq_ignore_ascii_case("pushHistory") {
                return None;
            }
            let literal = args.strip_suffix(')')?.trim();
            let quote = literal.chars().next()?;
            if !matches!(quote, '\'' | '"') {
                return None;
            }
            href = literal.strip_prefix(quote)?.strip_suffix(quote)?;
            if href.is_empty() || href.contains([quote, '\\']) {
                return None;
            }
        }
    }
    let url = base.join(href).ok()?;
    matches!(url.scheme(), "http" | "https").then_some(Some(url))
}

/// Collect navigation advertised by an already loaded chapter document.
/// An absent direction is different from an explicitly disabled link.
pub(crate) fn from_html(page: &str, document: &str) -> Option<Value> {
    let base = Url::parse(page).ok()?;
    let mut directions = [None, None];
    for link in Html::parse_document(document).select(&ANCHORS) {
        let text = link.text().collect::<String>();
        let label = [link.attr("aria-label"), link.attr("title"), Some(&text)]
            .into_iter()
            .flatten()
            .map(str::trim)
            .find(|s| !s.is_empty())
            .unwrap_or("");
        let label = label
            .to_lowercase()
            .replace(|c: char| c.is_whitespace() || "←→‹›«»".contains(c), "");
        let index = match label.as_str() {
            "上一章" | "上一话" | "上一話" | "上一回" | "previouschapter" | "prevchapter" => {
                0
            }
            "下一章" | "下一话" | "下一話" | "下一回" | "nextchapter" => 1,
            _ => continue,
        };
        let target = destination(&base, link.attr("href").unwrap_or(""))?;
        if directions[index].as_ref().is_some_and(|old| old != &target) {
            return None;
        }
        directions[index] = Some(target);
    }
    let [Some(previous), Some(next)] = directions else {
        return None;
    };
    if previous == next {
        return None;
    }
    Some(json!({"previous": previous.map(String::from), "next": next.map(String::from)}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn requires_consistent_directions_from_the_chapter_page() {
        let page = "https://reader.test/book/2/";
        let prev = "<a href='../1/' aria-label='Previous chapter'>←</a>";
        let next = r#"<a href="javascript:pushHistory('../3/');">下 一 話 ›</a>"#;
        let links = from_html(page, &format!("{prev}{prev}{next}")).unwrap();
        assert_eq!(
            links,
            json!({"previous":"https://reader.test/book/1/","next":"https://reader.test/book/3/"})
        );
        assert!(from_html(page, prev).is_none());
        assert!(from_html(page, &format!("{prev}{next}<a href='/other'>下一章</a>")).is_none());
        assert!(from_html(page, &format!("{prev}<a href='javascript:go()'>下一章</a>")).is_none());
        assert!(from_html(page, &format!("{prev}<a href='file:///tmp'>下一章</a>")).is_none());
        assert_eq!(
            from_html(page, &format!("{prev}<a href='#'>下一章</a>")).unwrap()["next"],
            Value::Null
        );
    }
}
