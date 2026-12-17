//! Parse plain subtitle text from the same bounded input for online and offline playback.

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cue {
    pub start_ms: i64,
    pub end_ms: Option<i64>,
    pub text: String,
}

/// One LRC line may repeat a long label for thousands of timestamps. Bound the
/// expanded representation as well as the input. Never publish a partial track.
const MAX_LYRIC_BYTES: usize = 16 * 1024 * 1024;

pub fn parse(text: &str, format: &str) -> Vec<Cue> {
    let text = text.trim_start_matches('\u{feff}');
    let format = format.trim_start_matches('.');
    if format.eq_ignore_ascii_case("lrc") {
        lyrics(lines(text), MAX_LYRIC_BYTES).unwrap_or_default()
    } else if format.eq_ignore_ascii_case("srt") || format.eq_ignore_ascii_case("vtt") {
        blocks(lines(text))
    } else {
        Vec::new()
    }
}

// Split CR, LF and CRLF without allocating a normalized copy of the entire file.
fn lines(mut input: &str) -> impl Iterator<Item = &str> {
    std::iter::from_fn(move || {
        if input.is_empty() {
            return None;
        }
        let Some(end) = input.find(['\r', '\n']) else {
            return Some(std::mem::take(&mut input));
        };
        let line = &input[..end];
        let after = if input[end..].starts_with("\r\n") {
            2
        } else {
            1
        };
        input = &input[end + after..];
        Some(line)
    })
}

fn clean(mut text: &str) -> String {
    const ENTITIES: [(&str, char); 6] = [
        ("&lt;", '<'),
        ("&gt;", '>'),
        ("&quot;", '"'),
        ("&apos;", '\''),
        ("&nbsp;", ' '),
        ("&amp;", '&'),
    ];
    let mut out = String::new();
    let mut markup = true;
    while let Some(i) = text.find(['<', '&']) {
        out.push_str(&text[..i]);
        text = &text[i..];
        if text.starts_with('<') && markup {
            if let Some(end) = text.find('>') {
                text = &text[end + 1..];
                continue;
            }
            // Unclosed markup is literal text. Avoid repeatedly scanning the tail.
            markup = false;
        }
        if let Some(&(token, ch)) = ENTITIES.iter().find(|(token, _)| text.starts_with(token)) {
            out.push(ch);
            text = &text[token.len()..];
        } else {
            out.push_str(&text[..1]);
            text = &text[1..];
        }
    }
    if out.is_empty() {
        return text.trim().to_owned();
    }
    out.push_str(text);
    let trimmed = out.trim();
    if trimmed.len() == out.len() {
        out
    } else {
        trimmed.to_owned()
    }
}

fn number(digits: &str, min: usize, max: usize) -> Option<i64> {
    if !(min..=max).contains(&digits.len()) || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    digits.parse().ok()
}

fn fraction(digits: &str) -> Option<i64> {
    let value = number(digits, 1, 3)?;
    Some(value * [100, 10, 1][digits.len() - 1])
}

fn timestamp(clock: &str, is_lyric: bool) -> Option<i64> {
    let (first, rest) = clock.split_once(':')?;
    let (minutes, seconds, millis) = if is_lyric {
        let (seconds, ms) = match rest.split_once(['.', ':']) {
            Some((whole, digits)) => (whole, fraction(digits)?),
            None => (rest, 0),
        };
        (number(first, 1, 3)?, seconds, ms)
    } else {
        let (hours, minutes, rest) = match rest.split_once(':') {
            Some((minutes, rest)) => (number(first, 1, 3)?, minutes, rest),
            None => (0, first, rest),
        };
        let minutes = number(minutes, 1, 2).filter(|n| *n < 60)?;
        let (seconds, digits) = rest.split_once(['.', ','])?;
        (hours * 60 + minutes, seconds, fraction(digits)?)
    };
    let seconds = number(seconds, 2, 2).filter(|n| *n < 60)?;
    Some((minutes * 60 + seconds) * 1000 + millis)
}

fn blocks<'a>(mut lines: impl Iterator<Item = &'a str>) -> Vec<Cue> {
    let mut cues = Vec::new();
    let mut body = String::new();
    while let Some(line) = lines.next() {
        let mut fields = line.split_whitespace();
        let Some(first) = fields.next() else { continue };
        if matches!(first, "NOTE" | "STYLE" | "REGION") {
            for _ in lines.by_ref().take_while(|line| !line.trim().is_empty()) {}
            continue;
        }
        if fields.next() != Some("-->") {
            continue;
        }
        let Some(start_ms) = timestamp(first, false) else {
            continue;
        };
        let Some(end_ms) = fields.next().and_then(|end| timestamp(end, false)) else {
            continue;
        };
        if end_ms <= start_ms {
            continue;
        }
        body.clear();
        for part in lines.by_ref().take_while(|line| !line.trim().is_empty()) {
            if !body.is_empty() {
                body.push('\n');
            }
            body.push_str(part);
        }
        let text = clean(&body);
        if !text.is_empty() {
            cues.push(Cue {
                start_ms,
                end_ms: Some(end_ms),
                text,
            });
        }
    }
    cues.sort_by_key(|cue| cue.start_ms);
    cues
}

fn lyrics<'a>(lines: impl Iterator<Item = &'a str>, mut budget: usize) -> Option<Vec<Cue>> {
    let mut offset = 0;
    let mut cues = Vec::new();
    let mut stamps = Vec::new();
    for line in lines {
        let mut rest = line.trim();
        if let Some((tag, value)) = rest.strip_suffix(']').and_then(|s| s.split_once(':')) {
            if tag.eq_ignore_ascii_case("[offset") {
                offset = value.parse::<i64>().unwrap_or_default();
                continue;
            }
        }
        stamps.clear();
        while let Some((clock, tail)) = rest.strip_prefix('[').and_then(|s| s.split_once(']')) {
            let Some(time) = timestamp(clock, true) else {
                break;
            };
            stamps.push(time);
            rest = tail;
        }
        if stamps.is_empty() {
            continue;
        }
        let label = clean(rest);
        if label.is_empty() {
            continue;
        }
        budget = budget.checked_sub(label.len().checked_mul(stamps.len())?)?;
        // Move the original allocation to the last cue, avoiding a clone for one stamp.
        let (&last, previous) = stamps.split_last()?;
        for &start_ms in previous {
            cues.push(Cue {
                start_ms,
                end_ms: None,
                text: label.clone(),
            });
        }
        cues.push(Cue {
            start_ms: last,
            end_ms: None,
            text: label,
        });
    }
    // Apply offsets before grouping. Distinct timestamps can coincide at zero.
    cues.sort_by_key(|cue| cue.start_ms);
    let mut next = None;
    let mut end = None;
    for cue in cues.iter_mut().rev() {
        cue.start_ms = cue
            .start_ms
            .saturating_add(offset)
            .clamp(0, i64::from(i32::MAX));
        if next.is_some_and(|time| time > cue.start_ms) {
            end = next;
        }
        next = Some(cue.start_ms);
        cue.end_ms = end;
    }
    Some(cues)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timing_formats_and_invalid_fields() {
        assert_eq!(timestamp("12:34:56,789", false), Some(45_296_789));
        assert_eq!(timestamp("00:01.4", false), Some(1_400));
        assert_eq!(timestamp("02:03:04", true), Some(123_040));
        assert_eq!(timestamp("125:00", true), Some(7_500_000));
        for bad in [
            "-1:00.0",
            "60:01.0",
            "1:60.0",
            "1:59.0001",
            "1:1.1",
            "1:01.",
            "é:00.1",
        ] {
            assert_eq!(timestamp(bad, false), None);
        }
    }

    #[test]
    fn vtt_filters_control_blocks_and_keeps_plain_text() {
        let input = "\u{feff}WEBVTT\r\n\r\nNOTE hidden\r00:00.0 --> 00:01.0\rcomment\r\r00:01.000 --> 00:02.500 align:start\n<v A>甲 &amp; <b>乙</b>\n&lt;test&gt;\n";
        assert_eq!(
            parse(input, ".VTT"),
            [Cue {
                start_ms: 1000,
                end_ms: Some(2500),
                text: "甲 & 乙\n<test>".into()
            }]
        );
        assert_eq!(clean("x < y &gt; 1"), "x < y > 1");
        assert_eq!(clean("&amp;lt;"), "&lt;");
    }

    #[test]
    fn srt_handles_ids_gaps_and_rejects_backwards_cues() {
        let input = "1\n00:00:04,050 --> 00:00:06,000\nB\n\n2\n00:00:01,0 --> 00:00:03,00\nA\n\n00:05.0 --> 00:04.0\nC";
        let cues = parse(input, "srt");
        assert_eq!(cues.len(), 2);
        assert_eq!((cues[0].start_ms, cues[1].start_ms), (1000, 4050));
        assert!(parse(input, "xml").is_empty());
    }

    #[test]
    fn shared_lyrics_and_negative_offsets_use_the_next_distinct_time() {
        let cues = parse(
            "[00:02.01][00:00.30]甲\n[00:02.01]乙\n[00:00.40]丙\n[OFFSET:-400]",
            "LRC",
        );
        assert_eq!(
            cues.iter().map(|c| c.start_ms).collect::<Vec<_>>(),
            [0, 0, 1610, 1610]
        );
        assert_eq!(
            cues.iter().map(|c| c.end_ms).collect::<Vec<_>>(),
            [Some(1610), Some(1610), None, None]
        );
        assert_eq!(cues[2].text, "甲");
        assert_eq!(cues[3].text, "乙");
    }

    #[test]
    fn expansion_is_atomic_and_bounded() {
        let input = "[00:01]OK\n[00:02][00:03]xy";
        assert!(lyrics(lines(input), 5).is_none());
        assert_eq!(lyrics(lines(input), 6).unwrap().len(), 3);
    }
}
