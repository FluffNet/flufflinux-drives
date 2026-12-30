//! Map desktop preferences to a catalog without changing the user's number formats.
const INVENTORY: &str = include_str!("../data/i18n/locales.txt");

#[derive(Debug, PartialEq, Eq)]
pub struct Language {
    pub catalog: &'static str,
    pub rtl: bool,
}

fn resolve(input: &str) -> Option<Language> {
    let (name, modifier) = input.trim().split_once('@').unwrap_or((input.trim(), ""));
    let name = name
        .split('.')
        .next()?
        .replace('-', "_")
        .to_ascii_lowercase();
    let modifier = modifier.to_ascii_lowercase();
    let base = name.split('_').next()?;
    let tag = match (base, modifier.as_str()) {
        ("sr", "latin" | "latn") => "sr_latn",
        ("ca", "valencia") => "ca_valencia",
        ("pa", "arabic" | "arab") => "pa_arab",
        ("ku", "arab" | "arabic" | "cyrillic") => return None,
        ("c" | "posix", _) => "en",
        ("zh", _) if name.contains("_hant") || name == "zh_mo" => "zh_hant",
        ("zh", _) if name.contains("_hans") || name == "zh" => "zh_hans",
        ("pa", _) if name.contains("_arab") => "pa_arab",
        ("pa", _) if name.contains("_guru") => "pa",
        ("sr", _) if name.contains("_latn") => "sr_latn",
        ("ca", _) if name.ends_with("_valencia") => "ca_valencia",
        ("ku", _) if !matches!(name.as_str(), "ku" | "ku_tr" | "ku_latn" | "ku_latn_tr") => {
            return None;
        }
        ("de", _) if name == "de_ch" => {
            return Some(Language {
                catalog: "de_CH",
                rtl: false,
            });
        }
        ("pt", _) if name == "pt_br" => {
            return Some(Language {
                catalog: "pt_BR",
                rtl: false,
            });
        }
        _ => &name,
    };
    let mut fallback = None;
    for row in INVENTORY
        .lines()
        .filter(|s| !s.starts_with('#') && !s.is_empty())
    {
        let mut fields = row.split_whitespace();
        let catalog = fields.next()?;
        let rtl = fields.next()? == "RTL";
        if tag.eq_ignore_ascii_case(catalog) || fields.any(|f| tag.eq_ignore_ascii_case(f)) {
            return Some(Language { catalog, rtl });
        }
        if catalog == base {
            fallback = Some(Language { catalog, rtl });
        }
    }
    fallback
}

pub fn desktop() -> Language {
    ["LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG"]
        .iter()
        .filter_map(|key| std::env::var(key).ok())
        .find_map(|list| list.split(':').find_map(resolve))
        .unwrap_or(Language {
            catalog: "en",
            rtl: false,
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn inventory() {
        let mut locales = std::collections::HashSet::new();
        let mut languages = std::collections::HashSet::new();
        for line in INVENTORY
            .lines()
            .filter(|s| !s.starts_with('#') && !s.is_empty())
        {
            let mut fields = line.split_whitespace();
            let code = fields.next().unwrap();
            assert!(languages.insert(code));
            let rtl = fields.next().unwrap() == "RTL";
            assert_eq!(
                rtl,
                matches!(code, "ar" | "he" | "fa" | "ps" | "pa_Arab" | "ug" | "ur")
            );
            assert_eq!(resolve(code), Some(Language { catalog: code, rtl }));
            for locale in fields {
                assert!(locales.insert(locale));
                let expected = match locale {
                    "pt_BR" | "de_CH" => locale,
                    _ => code,
                };
                let encoded = if let Some((base, modifier)) = locale.split_once('@') {
                    format!("{base}.UTF-8@{modifier}")
                } else {
                    format!("{locale}.UTF-8")
                };
                let lang = resolve(&encoded).unwrap();
                assert_eq!(lang.catalog, expected, "{encoded}");
                assert_eq!(lang.rtl, rtl);
            }
        }
        assert_eq!((languages.len(), locales.len()), (96, 172));
    }
    #[test]
    fn launcher_covers_project_locales_and_disk_search() {
        let mut fields = std::collections::HashMap::new();
        for (key, value) in include_str!("../data/com.flufflinux.drives.desktop")
            .lines()
            .filter_map(|line| line.split_once('='))
        {
            assert!(fields.insert(key, value).is_none(), "duplicate {key}");
        }
        for category in ["System", "Utility"] {
            assert!(fields["Categories"].split(';').any(|c| c == category));
        }
        for line in INVENTORY.lines().filter(|s| !s.starts_with('#')) {
            for locale in line.split_whitespace().skip(2) {
                let base = locale.split('_').next().unwrap();
                // Preserve script and regional overrides before language fallback.
                let tag = match locale {
                    "pa_PK" | "sr_RS@latin" | "ca_ES@valencia" | "de_CH" | "pt_BR" => locale,
                    _ if base == "zh" => locale,
                    _ => base,
                };
                for field in ["Name", "GenericName", "Comment", "Keywords"] {
                    let key = if tag == "en" {
                        field.to_owned()
                    } else {
                        format!("{field}[{tag}]")
                    };
                    let value = fields[key.as_str()];
                    assert!(!value.trim().is_empty(), "{key}");
                    if field == "Keywords" {
                        for word in ["disk", "disks"] {
                            assert!(value.split(';').any(|k| k == word), "{key}: {word}");
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn scripts_and_regions() {
        for (input, output) in [
            ("zh-Hant-HK", "zh_Hant"),
            ("sr-Latn-RS", "sr_Latn"),
            ("sr-Cyrl", "sr"),
            ("pa-Arab-PK", "pa_Arab"),
            ("pa-Guru", "pa"),
            ("ca-ES-valencia", "ca_valencia"),
            ("fr_CA:fr:en", "fr"),
            ("unavailable:pt_BR:pt", "pt_BR"),
            ("C.UTF-8", "en"),
        ] {
            assert_eq!(input.split(':').find_map(resolve).unwrap().catalog, output);
        }
        assert!(resolve("ku_IQ").is_none());
        assert!(resolve("ku-Arab").is_none());
    }

    // Compare the simple, non-plural TS messages that lrelease combines for each
    // catalog. Context matters because the same source may occur on several pages.
    fn messages(file: &str) -> std::collections::BTreeSet<(String, String)> {
        let xml = std::fs::read_to_string(file).unwrap_or_else(|e| panic!("{file}: {e}"));
        let mut keys = std::collections::BTreeSet::new();
        let arguments = |text: &str| {
            let mut args: Vec<_> = text
                .as_bytes()
                .windows(2)
                .filter(|w| w[0] == b'%' && w[1].is_ascii_digit())
                .map(|w| w[1])
                .collect();
            args.sort_unstable();
            args
        };
        for context in xml.split("<context>").skip(1) {
            let name = context
                .split_once("<name>")
                .unwrap()
                .1
                .split('<')
                .next()
                .unwrap();
            for message in context.split("<message>").skip(1) {
                let source = message
                    .split_once("<source>")
                    .unwrap()
                    .1
                    .split('<')
                    .next()
                    .unwrap();
                let value = message
                    .split_once("<translation>")
                    .unwrap_or_else(|| panic!("{file}: {source}"))
                    .1
                    .split('<')
                    .next()
                    .unwrap();
                assert!(!value.is_empty(), "{file}: {source}");
                assert_eq!(arguments(source), arguments(value), "{file}: {source}");
                // Placeholder examples such as 123 can survive in local digits
                // even when the correct %1 placeholder is also present.
                if source.contains("%1") {
                    for number in value.split(|c: char| !c.is_numeric()) {
                        assert!(
                            number.chars().count() < 3 || source.contains(number),
                            "{file}: unexpected number {number} in {source}"
                        );
                    }
                }
                if file.ends_with("_sr_Latn.ts") {
                    assert!(
                        !value
                            .chars()
                            .any(|c| ('\u{0400}'..='\u{04ff}').contains(&c)),
                        "{file}: {source}"
                    );
                }
                if file.ends_with("_pa_Arab.ts") {
                    assert!(
                        !value
                            .chars()
                            .any(|c| ('\u{0a00}'..='\u{0a7f}').contains(&c)),
                        "{file}: {source}"
                    );
                }
                let required = match source {
                    "GUID Partition Table (GPT)" => "GPT",
                    "Master Boot Record (MBR)" => "MBR",
                    "USB Drive" => "USB",
                    _ => "",
                };
                assert!(value.contains(required), "{file}: {source}");
                if source == "less than 0.01%" {
                    assert!(
                        ["0.01", "0,01", "୦.୦୧"].iter().any(|n| value.contains(n)),
                        "{file}: {source}"
                    );
                }
                for literal in [
                    "e2fsprogs",
                    "ntfs-3g",
                    "0x83",
                    "cryptsetup reencrypt --resume-only",
                    "chkdsk /f",
                    "/etc/crypttab",
                    "/boot",
                    "/mnt",
                    "*.img.xz",
                    "*.img *.iso *.raw *.xz *.XZ",
                ] {
                    if source.contains(literal) {
                        assert!(value.contains(literal), "{file}: {source}");
                    }
                }
                assert!(
                    keys.insert((name.to_owned(), source.to_owned())),
                    "{file}: {source}"
                );
            }
        }
        assert!(!keys.is_empty(), "{file}");
        keys
    }

    #[test]
    fn catalog_coverage() {
        for domain in ["drives", "storage"] {
            let reference = messages(&format!("data/i18n/{domain}_de.ts"));
            for code in INVENTORY
                .lines()
                .filter(|line| !line.starts_with('#'))
                .filter_map(|line| line.split_whitespace().next())
                .filter(|code| *code != "en")
                .chain(["de_CH", "pt_BR"])
            {
                let file = format!("data/i18n/{domain}_{code}.ts");
                let actual = messages(&file);
                assert!(
                    reference == actual,
                    "{file}: {:?}",
                    reference.symmetric_difference(&actual).next()
                );
            }
        }
    }
}
