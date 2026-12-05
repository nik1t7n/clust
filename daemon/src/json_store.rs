//! Small JSON files that several processes change: clauded and every session's `clauded mcp`
//! process (links between sessions, proposals, bound pull requests, session settings).
//!
//! Why (audit 2026-12-05): each writer used to read the file, change its copy and write it back
//! through one fixed temp name, with no lock. Two sessions starting children at once lost each
//! other's entries, two writers could tear the temp file, and a read that failed (a torn or
//! half-written file) produced an empty map that the next writer saved, erasing every link.
//!
//! Now a change is a read-modify-write under an exclusive `flock` on a lock file beside the store,
//! written to a temp file unique to the writer and renamed over the store (readers without the
//! lock always see a whole file). A store that exists but does not parse is never overwritten:
//! the change is refused and the file is left for a person to look at.

use std::fs::OpenOptions;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};
use serde_json::{Map, Value};

/// The store as it is now; empty when it does not exist or cannot be read (for reads only).
pub fn read(path: &Path) -> Map<String, Value> {
    std::fs::read_to_string(path).ok().and_then(|t| serde_json::from_str::<Value>(&t).ok()).and_then(|v| v.as_object().cloned()).unwrap_or_default()
}

/// Holds the store's lock until dropped.
struct Lock(std::fs::File);

impl Drop for Lock {
    fn drop(&mut self) {
        unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
    }
}

fn lock(path: &Path) -> Result<Lock> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let lp: PathBuf = {
        let mut s = path.as_os_str().to_owned();
        s.push(".lock");
        s.into()
    };
    let f = OpenOptions::new().create(true).write(true).truncate(false).open(&lp)?;
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(anyhow!("cannot lock {}: {}", lp.display(), std::io::Error::last_os_error()));
    }
    Ok(Lock(f))
}

fn load_strict(path: &Path) -> Result<Map<String, Value>> {
    match std::fs::read_to_string(path) {
        Ok(t) if t.trim().is_empty() => Ok(Map::new()),
        Ok(t) => match serde_json::from_str::<Value>(&t) {
            Ok(Value::Object(m)) => Ok(m),
            _ => Err(anyhow!("{} does not hold a JSON object; it was left as it is and nothing was changed", path.display())),
        },
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Map::new()),
        Err(e) => Err(anyhow!("cannot read {}: {}", path.display(), e)),
    }
}

fn write(path: &Path, m: &Map<String, Value>) -> Result<()> {
    let tmp: PathBuf = {
        let mut s = path.as_os_str().to_owned();
        s.push(format!(".{}.{}.tmp", std::process::id(), uuid::Uuid::new_v4().simple()));
        s.into()
    };
    std::fs::write(&tmp, serde_json::to_string_pretty(&Value::Object(m.clone()))?)?;
    std::fs::rename(&tmp, path).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        anyhow!("cannot write {}: {}", path.display(), e)
    })
}

/// Changes the store under its lock. `f` sees the current content and returns what the caller
/// needs; the store is written only when `f` returns Ok.
pub fn update<R>(path: &Path, f: impl FnOnce(&mut Map<String, Value>) -> Result<R>) -> Result<R> {
    let _l = lock(path)?;
    let mut m = load_strict(path)?;
    let r = f(&mut m)?;
    write(path, &m)?;
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parallel_writers_keep_every_entry() {
        let dir = std::env::temp_dir().join(format!("clust-store-{}", uuid::Uuid::new_v4().simple()));
        let p = dir.join("s.json");
        let hs: Vec<_> = (0..16)
            .map(|i| {
                let p = p.clone();
                std::thread::spawn(move || update(&p, |m| Ok(m.insert(format!("k{i}"), Value::from(i)))).unwrap())
            })
            .collect();
        for h in hs {
            h.join().unwrap();
        }
        assert_eq!(read(&p).len(), 16);
        std::fs::write(&p, "{torn").unwrap();
        assert!(update(&p, |m| Ok(m.insert("x".into(), Value::Null))).is_err());
        assert_eq!(std::fs::read_to_string(&p).unwrap(), "{torn");
        let _ = std::fs::remove_dir_all(dir);
    }
}
