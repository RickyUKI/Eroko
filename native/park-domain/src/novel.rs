//! A chapter is stored as UTF-8. Bookmarks, translations and Apple text views
//! use UTF-16 units. Walk UTF-8 once without materializing a UTF-16 chapter.
use std::ops::Range;

#[derive(Debug, PartialEq, Eq)]
pub struct TextSegment {
    pub source: Range<usize>,
    pub translate: bool,
}

#[derive(Clone, Copy, PartialEq)]
pub enum NovelMode {
    Original,
    Translated,
    Bilingual,
}

#[derive(Default)]
struct Coordinates {
    units: usize,
    // Only supplementary characters need an entry. A position on a trailing
    // surrogate always snaps to the start of the same scalar.
    trailing: Vec<usize>,
}

impl Coordinates {
    fn advance(&mut self, ch: char) {
        if ch.len_utf16() == 2 {
            self.trailing.push(self.units + 1);
        }
        self.units += ch.len_utf16();
    }

    fn extend(&mut self, text: &str) {
        if text.is_ascii() {
            self.units += text.len();
        } else {
            for ch in text.chars() {
                self.advance(ch);
            }
        }
    }

    fn clamp(&self, requested: usize) -> usize {
        let at = requested.min(self.units);
        at - usize::from(self.trailing.binary_search(&at).is_ok())
    }
}

/// Translate a sequence of increasing UTF-16 boundaries to borrowed UTF-8 slices.
struct Source<'a> {
    rest: &'a str,
    index: Coordinates,
}

impl<'a> Source<'a> {
    fn take_until(&mut self, end: usize) -> Option<&'a str> {
        if end < self.index.units {
            return None;
        }
        let before = self.rest;
        while self.index.units < end {
            let ch = self.rest.chars().next()?;
            self.rest = &self.rest[ch.len_utf8()..];
            self.index.advance(ch);
        }
        if end != self.index.units {
            return None;
        }
        Some(&before[..before.len() - self.rest.len()])
    }
}

struct Span {
    source: Range<usize>,
    shown: Range<usize>,
}

#[derive(Default)]
pub struct NovelText {
    pub text: String,
    source: Coordinates,
    shown: Coordinates,
    spans: Vec<Span>,
    // Only the primary presentation of each source range participates in
    // source -> display lookup. All visible spans support reverse lookup.
    primary: Vec<usize>,
}

impl NovelText {
    pub fn new<'a>(
        text: String,
        mode: NovelMode,
        translations: impl IntoIterator<Item = (i64, i64, &'a str)>,
    ) -> Option<Self> {
        let mut entries = translations.into_iter().peekable();
        if mode == NovelMode::Original || entries.peek().is_none() {
            let mut source = Coordinates::default();
            source.extend(&text);
            return Some(Self {
                text,
                source,
                ..Self::default()
            });
        }

        let mut input = Source {
            rest: &text,
            index: Coordinates::default(),
        };
        let mut output = Self {
            text: String::with_capacity(text.len()),
            ..Self::default()
        };
        for (start, end, translation) in entries {
            let start = usize::try_from(start).ok()?;
            let end = usize::try_from(end).ok()?;
            let cursor = input.index.units;
            if start < cursor || start >= end || translation.is_empty() {
                return None;
            }

            if start > cursor {
                output.append(cursor..start, input.take_until(start)?, true);
            }
            let original = input.take_until(end)?;
            if mode == NovelMode::Bilingual {
                output.append(start..end, original, true);
                output.append(end..end, "\n", false);
            }
            output.append(start..end, translation, mode == NovelMode::Translated);
        }
        if !input.rest.is_empty() {
            let start = input.index.units;
            input.index.extend(input.rest);
            output.append(start..input.index.units, input.rest, true);
        }
        output.source = input.index;
        Some(output)
    }

    fn append(&mut self, source: Range<usize>, segment: &str, primary: bool) {
        let begin = self.shown.units;
        self.text.push_str(segment);
        self.shown.extend(segment);
        if primary {
            self.primary.push(self.spans.len());
        }
        self.spans.push(Span {
            source,
            shown: begin..self.shown.units,
        });
    }

    pub fn valid_offsets(&self) -> bool {
        i32::try_from(self.source.units.max(self.shown.units)).is_ok()
    }

    pub fn displayed(&self, offset: usize) -> usize {
        let at = self.source.clamp(offset);
        if self.primary.is_empty() {
            return at;
        }
        let i = self
            .primary
            .partition_point(|&id| self.spans[id].source.end <= at);
        let Some(&id) = self.primary.get(i) else {
            return self.shown.units;
        };
        let span = &self.spans[id];
        self.shown.clamp(project(at, &span.source, &span.shown))
    }

    pub fn source(&self, offset: usize) -> usize {
        if self.spans.is_empty() {
            return self.source.clamp(offset);
        }
        let at = self.shown.clamp(offset);
        let i = self.spans.partition_point(|span| span.shown.end <= at);
        let Some(span) = self.spans.get(i) else {
            return self.source.units;
        };
        self.source.clamp(project(at, &span.shown, &span.source))
    }
}

fn project(at: usize, from: &Range<usize>, to: &Range<usize>) -> usize {
    // Every queried origin span is nonempty, including the bilingual newline.
    let offset = (at - from.start) as u128 * to.len() as u128 / from.len() as u128;
    to.start + offset as usize
}

// These boundaries are part of the persisted v0.15.4 translation contract.
// Breaks are runs of two or more newlines separated by optional spacing.
pub fn translation_segments(text: &str) -> Vec<TextSegment> {
    let mut pieces = Vec::new();
    let mut cursor = 0;
    let mut newlines = text.match_indices('\n').map(|(i, _)| i).peekable();
    while let Some(first) = newlines.next() {
        let mut end = first + 1;
        while let Some(&next) = newlines.peek() {
            if !text[end..next].chars().all(break_space) {
                break;
            }
            newlines.next();
            end = next + 1;
        }
        if end > first + 1 {
            paragraph(text, cursor..first, &mut pieces);
            pieces.push(TextSegment {
                source: first..end,
                translate: false,
            });
            cursor = end;
        }
    }
    paragraph(text, cursor..text.len(), &mut pieces);
    pieces
}

fn space(ch: char) -> bool {
    ch.is_whitespace() || ch == '\u{feff}'
}

fn break_space(ch: char) -> bool {
    // Keep the previous regex-lite whitespace set (NEL is not a paragraph break).
    space(ch) && ch != '\u{85}'
}

fn chunk_len(text: &str) -> usize {
    const LIMIT: usize = 800;
    if text.len() <= LIMIT {
        return text.len();
    }
    let mut used = 0;
    let mut punctuation = None;
    for (byte, ch) in text.char_indices() {
        if used + ch.len_utf16() > LIMIT {
            return match punctuation {
                Some((count, end)) if count >= used / 2 => end,
                _ => byte,
            };
        }
        used += ch.len_utf16();
        if space(ch) || ".!?。！？；;".contains(ch) {
            punctuation = Some((used, byte + ch.len_utf8()));
        }
    }
    text.len()
}

fn paragraph(text: &str, range: Range<usize>, pieces: &mut Vec<TextSegment>) {
    let mut start = range.start;
    while start < range.end {
        let end = start + chunk_len(&text[start..range.end]);
        let chunk = &text[start..end];
        let content = chunk.trim_start_matches(space);
        let left = end - content.len();
        let right = left + content.trim_end_matches(space).len();
        for (source, translate) in [
            (start..left, false),
            (left..right, true),
            (right..end, false),
        ] {
            if !source.is_empty() {
                pieces.push(TextSegment { source, translate });
            }
        }
        start = end;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_offsets_snap_to_valid_scalar_boundaries() {
        for mode in [
            NovelMode::Original,
            NovelMode::Translated,
            NovelMode::Bilingual,
        ] {
            let model = NovelText::new("甲🌿乙".into(), mode, []).unwrap();
            assert!(model.valid_offsets());
            assert_eq!(model.displayed(2), 1);
            assert_eq!(model.source(2), 1);
            assert_eq!(model.displayed(usize::MAX), 4);
            assert_eq!(model.source(usize::MAX), 4);
        }
    }

    #[test]
    fn malformed_boundaries_and_overlaps_fail_atomically() {
        for invalid in [
            vec![(-1, 1, "a")],
            vec![(0, 0, "a")],
            vec![(1, 2, "a")],
            vec![(2, 3, "a")],
            vec![(1, 5, "a")],
            vec![(1, 3, "")],
            vec![(0, 3, "a"), (1, 4, "b")],
        ] {
            assert!(NovelText::new("甲🌿乙".into(), NovelMode::Translated, invalid).is_none());
        }
    }

    #[test]
    fn translated_spans_keep_untranslated_text_and_avoid_half_surrogates() {
        let model = NovelText::new(
            "abcd🌿z".into(),
            NovelMode::Translated,
            [(1, 3, "🌊"), (4, 6, "1234")],
        )
        .unwrap();
        assert_eq!(model.text, "a🌊d1234z");
        assert_eq!(model.displayed(2), 1);
        assert_eq!(model.displayed(5), 4);
        assert_eq!(model.source(7), 4);
        assert_eq!(model.source(9), 7);
    }

    #[test]
    fn bilingual_reverse_mapping_prefers_the_original_on_return() {
        let model =
            NovelText::new("山海记".into(), NovelMode::Bilingual, [(0, 2, "ABCD")]).unwrap();
        assert_eq!(model.text, "山海\nABCD记");
        assert_eq!(model.source(2), 2);
        assert_eq!(model.source(3), 0);
        assert_eq!(model.source(6), 1);
        assert_eq!(model.displayed(model.source(6)), 1);
        assert_eq!(model.displayed(2), 7);
    }

    #[test]
    fn segmentation_preserves_source_bytes_and_utf16_budget() {
        let text = format!(
            "\u{feff} {}。{}  \n\u{3000}\n\n \t{}\n",
            "山".repeat(420),
            "🌊".repeat(420),
            "a".repeat(998)
        );
        let pieces = translation_segments(&text);
        let mut cursor = 0;
        for piece in &pieces {
            assert_eq!(piece.source.start, cursor);
            let chunk = &text[piece.source.clone()];
            assert!(!chunk.is_empty());
            if piece.translate {
                assert_eq!(chunk, chunk.trim_matches(space));
                assert!(chunk.encode_utf16().count() <= 800);
            }
            cursor = piece.source.end;
        }
        assert_eq!(cursor, text.len());
        assert!(text[pieces.iter().find(|p| p.translate).unwrap().source.clone()].ends_with('。'));
    }
}
