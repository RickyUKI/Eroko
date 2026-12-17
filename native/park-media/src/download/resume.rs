//! Resume only a matching, strongly identified representation. A full response
//! replaces any partial bytes. No output file is opened until the range, length,
//! and validator have been checked together.
use super::{header, Error, Result, Value};
use http::{HeaderMap, HeaderValue};
use std::{fs::File, io::Read, path::Path};

pub(super) struct Resume {
    offset: u64,
    total: u64,
    validator: HeaderValue,
}

pub(super) fn load(journal: &Path, path: &Path, address: &str) -> Option<Resume> {
    let mut bytes = Vec::new();
    File::open(journal)
        .ok()?
        .take(4096)
        .read_to_end(&mut bytes)
        .ok()?;
    if bytes.len() >= 4096 {
        return None;
    }
    let row: Value = serde_json::from_slice(&bytes).ok()?;
    let offset = path.metadata().ok()?.len();
    Resume::from_receipt(&row, offset, address)
}

impl Resume {
    fn from_receipt(row: &Value, offset: u64, address: &str) -> Option<Self> {
        let total = row["length"].as_u64()?;
        let tag = row["validator"].as_str()?;
        if row["address"] != address
            || offset == 0
            || offset >= total
            || tag.trim().is_empty()
            || tag.starts_with("W/")
        {
            return None;
        }
        Some(Self {
            offset,
            total,
            validator: HeaderValue::from_str(tag).ok()?,
        })
    }

    pub(super) fn request(&self, headers: &mut HeaderMap) -> Result<()> {
        headers.insert(
            header::RANGE,
            HeaderValue::from_str(&format!("bytes={}-", self.offset))
                .map_err(|_| Error::Unavailable)?,
        );
        headers.insert(header::IF_RANGE, self.validator.clone());
        Ok(())
    }
}

fn integer(s: &str) -> Option<u64> {
    if s.bytes().all(|b| b.is_ascii_digit()) {
        s.parse().ok()
    } else {
        None
    }
}

fn content_range(value: &str) -> Option<(u64, u64)> {
    let (range, total) = value.strip_prefix("bytes ")?.split_once('/')?;
    let (start, last) = range.split_once('-')?;
    let start = integer(start)?;
    let total = integer(total)?;
    if integer(last)?.checked_add(1)? != total || total <= start {
        return None;
    }
    Some((start, total))
}

pub(super) struct Transfer<'a> {
    pub offset: u64,
    pub total: Option<u64>,
    pub validator: &'a str,
}

pub(super) fn validate<'a>(
    resume: Option<&Resume>,
    status: u16,
    headers: &'a HeaderMap,
    game: bool,
) -> Result<Transfer<'a>> {
    if headers
        .get(header::CONTENT_ENCODING)
        .is_some_and(|value| value != "identity")
    {
        return Err(Error::Unavailable);
    }
    if game {
        let mime = headers
            .get(header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or_default()
            .to_ascii_lowercase();
        if status != 200
            || mime.starts_with("text/")
            || mime.contains("json")
            || mime.contains("html")
        {
            return Err(Error::Unavailable);
        }
    }
    let validator = headers
        .get(header::ETAG)
        .and_then(|value| value.to_str().ok())
        .filter(|tag| !tag.is_empty() && !tag.starts_with("W/"))
        .or_else(|| {
            headers
                .get(header::LAST_MODIFIED)
                .and_then(|v| v.to_str().ok())
        })
        .unwrap_or("");
    let length = headers
        .get(header::CONTENT_LENGTH)
        .map(|v| v.to_str().ok().and_then(integer).ok_or(Error::Unavailable))
        .transpose()?;
    match status {
        200 => Ok(Transfer {
            offset: 0,
            total: length,
            validator,
        }),
        206 => {
            let (offset, total) = headers
                .get(header::CONTENT_RANGE)
                .and_then(|s| content_range(s.to_str().ok()?))
                .ok_or(Error::Unavailable)?;
            if length.is_some_and(|n| n != total - offset)
                || resume.map_or(0, |r| r.offset) != offset
                || resume.is_some_and(|r| r.total != total || r.validator != validator)
            {
                return Err(Error::Unavailable);
            }
            Ok(Transfer {
                offset,
                total: Some(total),
                validator,
            })
        }
        _ => Err(Error::Unavailable),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn resumes_only_a_matching_strong_receipt() {
        let mut receipt = json!({"length":10,"validator":"\"a\"","address":"id"});
        for n in [0, 10, 11] {
            assert!(Resume::from_receipt(&receipt, n, "id").is_none());
        }
        assert!(Resume::from_receipt(&receipt, 3, "other").is_none());
        let valid = Resume::from_receipt(&receipt, 3, "id").unwrap();
        let mut headers = HeaderMap::new();
        valid.request(&mut headers).unwrap();
        assert_eq!(headers[header::RANGE], "bytes=3-");
        assert_eq!(headers[header::IF_RANGE], "\"a\"");
        for bad in ["W/\"a\"", "", "bad\nvalue"] {
            receipt["validator"] = bad.into();
            assert!(Resume::from_receipt(&receipt, 3, "id").is_none());
        }
    }

    #[test]
    fn checks_response_before_appending_and_resets_on_full_replacement() {
        let receipt = json!({"length":10,"validator":"\"a\"","address":"id"});
        let resume = Resume::from_receipt(&receipt, 3, "id");
        let mut headers = HeaderMap::new();
        headers.insert(header::CONTENT_LENGTH, "7".parse().unwrap());
        headers.insert(header::ETAG, "\"a\"".parse().unwrap());
        for value in [
            "bytes 3-9/11",
            "bytes 4-9/10",
            "bytes 3-7/10",
            "bytes 3-18446744073709551615/10",
            "bytes +3-9/10",
        ] {
            headers.insert(header::CONTENT_RANGE, value.parse().unwrap());
            assert!(validate(resume.as_ref(), 206, &headers, false).is_err());
        }
        headers.insert(header::CONTENT_RANGE, "bytes 3-9/10".parse().unwrap());
        let transfer = validate(resume.as_ref(), 206, &headers, false).unwrap();
        assert_eq!((transfer.offset, transfer.total), (3, Some(10)));
        assert!(validate(resume.as_ref(), 206, &headers, true).is_err());
        headers.insert(header::CONTENT_LENGTH, "8".parse().unwrap());
        assert!(validate(resume.as_ref(), 206, &headers, false).is_err());
        headers.insert(header::CONTENT_LENGTH, "7".parse().unwrap());
        headers.insert(header::ETAG, "\"b\"".parse().unwrap());
        assert!(validate(resume.as_ref(), 206, &headers, false).is_err());
        let transfer = validate(resume.as_ref(), 200, &headers, false).unwrap();
        assert_eq!((transfer.offset, transfer.total), (0, Some(7)));
        headers.insert(header::CONTENT_TYPE, "text/html".parse().unwrap());
        assert!(validate(None, 200, &headers, true).is_err());
        headers.insert(header::CONTENT_ENCODING, "gzip".parse().unwrap());
        assert!(validate(None, 200, &headers, false).is_err());
    }
}
