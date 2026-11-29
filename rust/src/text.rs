use std::{collections::HashMap, sync::OnceLock};

type Dictionaries = (HashMap<char, char>, HashMap<char, char>);
static DICTIONARIES: OnceLock<Dictionaries> = OnceLock::new();

fn dictionaries() -> &'static Dictionaries {
    DICTIONARIES.get_or_init(|| {
        let mut simplified = HashMap::new();
        let mut traditional = HashMap::new();
        let basic_han = '\u{4e00}'..='\u{9fff}';
        for line in include_str!("../../assets/opencc.txt").lines() {
            let chars: Vec<char> = line.chars().collect();
            if line.starts_with('#') || chars.len() != 2 {
                continue;
            }
            simplified.insert(chars[0], chars[1]);
            // Several simplified variants share one traditional character.
            // Prefer the basic Han form (開 → 开) over an extension such as 𫔭.
            let preferred = traditional.entry(chars[1]).or_insert(chars[0]);
            if basic_han.contains(&chars[0]) || !basic_han.contains(preferred) {
                *preferred = chars[0];
            }
        }
        (simplified, traditional)
    })
}

pub fn convert(text: &str, to_simplified: bool) -> String {
    let (simplified, traditional) = dictionaries();
    let map = if to_simplified {
        traditional
    } else {
        simplified
    };
    text.chars().map(|c| *map.get(&c).unwrap_or(&c)).collect()
}

pub fn contains(text: &str, traditional: bool) -> bool {
    let (s, t) = dictionaries();
    let map = if traditional { t } else { s };
    text.chars().any(|c| map.contains_key(&c))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conversion_preserves_unmapped_unicode() {
        assert_eq!(convert("简体漫画 😀 abc", false), "簡體漫畫 😀 abc");
        assert_eq!(convert("繁體漫畫 😀 abc", true), "繁体漫画 😀 abc");
        assert!(!contains("abc😀", false));
        assert!(contains("漫画", false));
        assert!(contains("漫畫", true));
    }

    #[test]
    fn reverse_conversion_prefers_common_forms_over_rare_variants() {
        assert_eq!(
            convert("開門買書、戰鬥、計劃", true),
            "开门买书、战斗、计划"
        );
        assert_eq!(convert("𫔭𧹒㓰", false), "開買劃");
    }
}
