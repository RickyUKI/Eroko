use regress::Regex;
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    sync::LazyLock,
};

#[derive(Deserialize)]
struct Vocabulary {
    presets: Vec<Preset>,
    aliases: Vec<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Preset {
    id: String,
    name: String,
    entries: Vec<String>,
    strong_entries: Vec<String>,
}

pub const BLOCK_VOCABULARY: &str = include_str!("block-vocabulary.json");
static VOCABULARY: LazyLock<Vocabulary> = LazyLock::new(|| {
    serde_json::from_str(BLOCK_VOCABULARY).expect("invalid packaged block vocabulary")
});

fn strings(value: &Value) -> Option<Vec<String>> {
    Some(
        value
            .as_array()?
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect(),
    )
}

pub(crate) fn alias_text(s: &str) -> bool {
    let rule = Rule::new(s);
    s.encode_utf16().count() <= 256
        && rule.scope.is_empty()
        && !rule.text.is_empty()
        && !rule.regex
        && !rule.glob
}
struct Rule<'a> {
    scope: String,
    text: &'a str,
    regex: bool,
    glob: bool,
}
impl<'a> Rule<'a> {
    fn new(raw: &'a str) -> Self {
        let raw = raw.trim();
        let (scope, value) = match raw.split_once(':') {
            Some((s, v)) if !s.eq_ignore_ascii_case("regex") => (s.trim().to_lowercase(), v.trim()),
            _ => (String::new(), raw),
        };
        let regex = value
            .get(..6)
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case("regex:"));
        let text = if regex { &value[6..] } else { value };
        Self {
            scope,
            text,
            regex,
            glob: !regex && text.contains(['*', '?']),
        }
    }
    fn compile(&self, title: bool, preset: bool) -> Option<Regex> {
        if self.text.is_empty() || title && self.scope == "tag" {
            return None;
        }
        let literal = regex_lite::escape(self.text);
        let exp = if self.regex
            || title
                && preset
                && self
                    .text
                    .contains(['[', ']', '(', ')', '+', '|', '\\', '^', '$'])
        {
            self.text.to_owned()
        } else if self.glob {
            let mut glob = String::new();
            for ch in self.text.chars() {
                match ch {
                    '*' => glob.push_str(r"[\s\S]*"),
                    '?' => glob.push_str(r"[\s\S]"),
                    _ => glob.push_str(&regex_lite::escape(&ch.to_string())),
                }
            }
            if title {
                glob
            } else {
                format!("^{glob}$")
            }
        } else if title
            && self
                .text
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || c == b' ')
        {
            format!("(?<![A-Za-z0-9]){literal}(?![A-Za-z0-9])")
        } else if title && preset {
            self.text.to_owned()
        } else if title {
            literal.clone()
        } else {
            format!("^{literal}$")
        };
        let compile = |s: &str| Regex::from_unicode(s.encode_utf16().map(u32::from), "i").ok();
        compile(&exp).or_else(|| if self.regex { None } else { compile(&literal) })
    }
}

struct Pattern {
    scope: String,
    label: String,
    pattern: Regex,
}

struct ExactTag {
    scope: String,
    label: String,
    // Number of non-indexed rules preceding this literal. The original
    // order determines the winning label, not the work's tag order.
    preceding: usize,
    order: usize,
}

pub struct BlockFilter {
    exact: HashMap<String, Vec<ExactTag>>,
    exact_count: usize,
    titles: Vec<Pattern>,
    rules: Vec<Pattern>,
    works: HashSet<String>,
    authors: HashSet<String>,
    author_works: HashSet<String>,
}
impl BlockFilter {
    pub fn rule_error(raw: &str) -> Option<&'static str> {
        let raw = raw.trim();
        let rule = Rule::new(raw);
        if rule.text.trim().is_empty() {
            return Some("请输入有效的屏蔽词");
        }
        if raw.encode_utf16().count() > 256 {
            return Some("屏蔽规则不能超过 256 个字符");
        }
        if rule.regex && rule.compile(false, false).is_none() {
            return Some("正则表达式无效");
        }
        if rule.glob
            && rule
                .text
                .chars()
                .all(|c| c == '*' || c == '?' || c.is_whitespace())
        {
            return Some("通配符规则必须包含具体文字");
        }
        None
    }
    pub fn from_settings(settings: &Value) -> Self {
        let mut filter = Self {
            exact: HashMap::new(),
            exact_count: 0,
            titles: vec![],
            rules: vec![],
            works: settings["blockedWorks"]
                .as_object()
                .into_iter()
                .flat_map(|v| v.keys().cloned())
                .collect(),
            authors: HashSet::new(),
            author_works: HashSet::new(),
        };
        if let Some(authors) = settings["blockedAuthors"].as_object() {
            for (id, rule) in authors {
                filter.authors.insert(id.clone());
                filter
                    .author_works
                    .extend(strings(&rule["works"]).unwrap_or_default());
            }
        }
        for raw in strings(&settings["blockedTags"]).unwrap_or_default() {
            let rule = Rule::new(&raw);
            let aliases = if !rule.regex && !rule.glob && !rule.text.is_empty() {
                strings(&settings["blockedTagAliases"][&raw]).unwrap_or_else(|| {
                    VOCABULARY
                        .aliases
                        .iter()
                        .find(|group| {
                            group
                                .iter()
                                .any(|s| s.to_lowercase() == rule.text.to_lowercase())
                        })
                        .into_iter()
                        .flatten()
                        .filter(|s| s.to_lowercase() != rule.text.to_lowercase())
                        .cloned()
                        .collect()
                })
            } else {
                vec![]
            };
            filter.add(&raw, &aliases, None);
        }
        for preset in &VOCABULARY.presets {
            let config = &settings["blockPresets"][&preset.id];
            if config["on"] != true {
                continue;
            }
            let strong = strings(&config["strongEntries"]);
            let mut entries = strings(&config["entries"]).unwrap_or_else(|| preset.entries.clone());
            if strong.is_none() {
                entries.retain(|e| !preset.strong_entries.contains(e));
            }
            if config["strong"] == true {
                entries.extend(strong.unwrap_or_else(|| preset.strong_entries.clone()));
            }
            let mut seen = HashSet::new();
            for raw in entries.into_iter().filter(|e| seen.insert(e.clone())) {
                if Rule::new(&raw).scope == "title" && config["title"] != true {
                    continue;
                }
                let aliases = strings(&config["aliases"][&raw]).unwrap_or_default();
                filter.add(
                    &raw,
                    &aliases,
                    Some((&preset.name, config["title"] == true)),
                );
            }
        }
        filter
    }

    fn add(&mut self, raw: &str, aliases: &[String], preset: Option<(&str, bool)>) {
        let scope = Rule::new(raw).scope;
        let expanded = std::iter::once(raw.trim().to_owned()).chain(aliases.iter().map(|alias| {
            if scope.is_empty() {
                alias.clone()
            } else {
                format!("{scope}:{alias}")
            }
        }));
        for entry in expanded {
            let rule = Rule::new(&entry);
            if let Some((name, true)) = preset {
                if let Some(pattern) = rule.compile(true, true) {
                    self.titles.push(Pattern {
                        scope: "title".into(),
                        label: format!("{name}：{entry}"),
                        pattern,
                    });
                }
            }
            if preset.is_some() && rule.scope == "title" {
                continue;
            }
            // Only use ASCII folding on literals whose other characters are
            // uncased. Keep other scripts on the legacy JS regexp path.
            if rule.scope != "title"
                && !rule.text.is_empty()
                && rule.text.chars().all(|c| {
                    c.is_ascii()
                        || matches!(c,
                    '\u{3040}'..='\u{30ff}' | '\u{3400}'..='\u{4dbf}' |
                    '\u{4e00}'..='\u{9fff}' | '\u{ac00}'..='\u{d7a3}')
                })
                && !rule.glob
                && !rule.regex
            {
                self.exact
                    .entry(rule.text.to_ascii_lowercase())
                    .or_default()
                    .push(ExactTag {
                        scope: rule.scope,
                        label: entry.to_lowercase(),
                        preceding: self.rules.len(),
                        order: self.exact_count,
                    });
                self.exact_count += 1;
                continue;
            }
            if let Some(pattern) = rule.compile(rule.scope == "title", false) {
                let label = if rule.regex {
                    entry.clone()
                } else {
                    entry.to_lowercase()
                };
                self.rules.push(Pattern {
                    scope: rule.scope,
                    label,
                    pattern,
                });
            }
        }
    }

    pub fn work_match(
        &self,
        source: &str,
        id: &str,
        title: &str,
        tags: &[String],
        authors: &[String],
    ) -> Option<String> {
        let uid = format!("{source}:{id}");
        if self.works.contains(&uid) {
            return Some("已屏蔽作品".into());
        }
        if self.author_works.contains(&uid)
            || authors.iter().any(|a| {
                self.authors
                    .contains(&format!("{source}:{}", a.trim().to_lowercase()))
            })
        {
            return Some("已屏蔽作者".into());
        }
        self.first_match(title, tags)
    }

    pub fn first_match(&self, title: &str, tags: &[String]) -> Option<String> {
        let mut hit: Option<&ExactTag> = None;
        let tags: Vec<_> = tags
            .iter()
            .map(|tag| {
                let (namespace, text) = tag.trim().split_once(':').unwrap_or(("", tag));
                let namespace = namespace.trim().to_lowercase();
                let text = text.trim();
                if !self.exact.is_empty() {
                    if let Some(rules) = self.exact.get(&text.to_ascii_lowercase()) {
                        for rule in rules {
                            if rule.scope.is_empty()
                                || rule.scope == "tag"
                                || rule.scope == namespace
                            {
                                if hit.is_none_or(|best| rule.order < best.order) {
                                    hit = Some(rule);
                                }
                                break;
                            }
                        }
                    }
                }
                (namespace, text, std::cell::OnceCell::<Vec<u16>>::new())
            })
            .collect();
        let title_bytes = std::cell::OnceCell::<Vec<u16>>::new();
        let end = hit.map_or(self.rules.len(), |r| r.preceding);
        for item in self.titles.iter().chain(&self.rules[..end]) {
            let matches = |value: &[u16]| item.pattern.find_from_ucs2(value, 0).next().is_some();
            let found = if item.scope == "title" {
                matches(title_bytes.get_or_init(|| title.encode_utf16().collect()))
            } else {
                tags.iter().any(|(namespace, text, bytes)| {
                    (item.scope.is_empty() || item.scope == "tag" || item.scope == *namespace)
                        && matches(bytes.get_or_init(|| text.encode_utf16().collect()))
                })
            };
            if found {
                return Some(item.label.clone());
            }
        }
        hit.map(|rule| rule.label.clone())
    }
}

#[test]
fn indexed_tag_rules_keep_namespace_alias_and_priority() {
    let filter = BlockFilter::from_settings(&serde_json::json!({
      "blockedTags":["type:bird", "f*sh", "lake", "title:mountain","sky","蓝色"],
      "blockedTagAliases":{"type:bird":["swan"]}
    }));
    let hit = |title: &str, tags: &[&str]| {
        filter.first_match(
            title,
            &tags.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
        )
    };
    assert_eq!(
        hit("", &["LAKE", "fish", "type:SWAN"]).as_deref(),
        Some("type:swan")
    );
    assert_eq!(hit("", &["lake", "Fish"]).as_deref(), Some("f*sh"));
    assert_eq!(hit("mountain", &["sky"]).as_deref(), Some("title:mountain"));
    assert_eq!(hit("mountain", &["foo:lake"]).as_deref(), Some("lake"));
    assert_eq!(hit("", &["foo:swan", "bluebird"]), None);
    assert_eq!(hit("", &["蓝色"]).as_deref(), Some("蓝色"));
}

#[test]
fn uncased_exact_tags_preserve_case_and_precedence() {
    let filter = BlockFilter::from_settings(&serde_json::json!({
        "blockedTags":["tag:插画ABC", "tag:カメラ", "tag:한글", "tag:École"]
    }));
    assert_eq!(filter.exact_count, 3);
    for (tag, expected) in [
        ("插画abc", "tag:插画abc"),
        ("カメラ", "tag:カメラ"),
        ("한글", "tag:한글"),
        ("école", "tag:école"),
    ] {
        assert_eq!(
            filter.first_match("", &[tag.into()]).as_deref(),
            Some(expected)
        );
    }
}
