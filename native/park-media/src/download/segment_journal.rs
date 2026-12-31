use std::{
    fs::{File, OpenOptions},
    io::{self, Read, Seek, SeekFrom, Write},
    path::Path,
};

const WIDTH: usize = 64;

pub(super) fn matches(path: &Path, signature: &str) -> io::Result<bool> {
    let mut file = match File::open(path) {
        Ok(file) => file,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(err) => return Err(err),
    };
    let mut header = [0; WIDTH];
    match file.read_exact(&mut header) {
        Ok(()) => Ok(signature.as_bytes() == header),
        Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => Ok(false),
        Err(err) => Err(err),
    }
}

// Segment files are still durable before their digests are recorded.
// A lost tail can only cost a re-download: resume verifies every file.
const BATCH: usize = 8;
pub(super) struct Journal {
    file: File,
    pending: usize,
}
impl Journal {
    pub(super) fn open(path: &Path) -> io::Result<Self> {
        Ok(Self {
            file: OpenOptions::new().read(true).write(true).open(path)?,
            pending: 0,
        })
    }

    fn position(&mut self, index: usize) -> io::Result<()> {
        let offset = u64::try_from(index)
            .ok()
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_mul(WIDTH as u64))
            .ok_or(io::ErrorKind::InvalidInput)?;
        self.file.seek(SeekFrom::Start(offset))?;
        Ok(())
    }

    pub(super) fn get(&mut self, index: usize) -> io::Result<Option<String>> {
        self.position(index)?;
        let mut value = [0; WIDTH];
        match self.file.read_exact(&mut value) {
            Ok(()) if value.iter().all(u8::is_ascii_hexdigit) => {
                Ok(String::from_utf8(value.to_vec()).ok())
            }
            Ok(()) => Ok(None),
            Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => Ok(None),
            Err(err) => Err(err),
        }
    }

    pub(super) fn record(&mut self, index: usize, digest: &str) -> io::Result<()> {
        if digest.len() != WIDTH || !digest.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        self.position(index)?;
        self.file.write_all(digest.as_bytes())?;
        self.pending += 1;
        if self.pending >= BATCH {
            self.flush()?;
        }
        Ok(())
    }

    pub(super) fn flush(&mut self) -> io::Result<()> {
        if self.pending > 0 {
            self.file.sync_data()?;
            self.pending = 0;
        }
        Ok(())
    }
}

#[test]
fn batches_and_flushes_short_tail() {
    let file = tempfile::NamedTempFile::new().unwrap();
    let mut journal = Journal::open(file.path()).unwrap();
    let digest = "a".repeat(WIDTH);
    for i in 0..=BATCH {
        journal.record(i, &digest).unwrap();
        assert_eq!(journal.pending, (i + 1) % BATCH);
    }
    journal.flush().unwrap();
    assert_eq!(journal.pending, 0);
    let mut saved = Journal::open(file.path()).unwrap();
    assert_eq!(saved.get(BATCH).unwrap(), Some(digest));
    assert_eq!(saved.get(BATCH + 1).unwrap(), None);
}
