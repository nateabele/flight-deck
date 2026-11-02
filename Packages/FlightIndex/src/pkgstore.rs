//! The persistent cache of parsed package sources.
//!
//! Package views (`pkgview`, `hexview`, `pkgview_swift`) are built on the first lookup of a
//! process by parsing a dependency's sources with tree-sitter, so every daemon start paid for
//! them again: about 3.4 CPU seconds of Rust crates and 0.6 of Elixir applications for one
//! tessera graph. This module keeps what those parses produced in a SQLite file of the store
//! root (`packages.fdpkg`), so a restart, or a second repository that names the same crate, npm
//! package, Mix dependency or SDK module, decodes it instead.
//!
//! **Why a file of its own.** Blob facts belong to one repository and live in its database; a
//! package belongs to no repository (about 140 tessera worktrees and every other Rust repository
//! of the machine share `serde@1.0.228`), so one copy per repository would repeat each crate once
//! per repository. A separate file also makes the cache purely additive: the repositories'
//! `SCHEMA_VERSION` is untouched, a package cache that cannot be read is deleted and rebuilt
//! without disturbing a repository, and `store::list_dbs` (which only looks at `*.db`) never
//! mistakes it for one.
//!
//! **Keys.** An entry is `(kind, key)` plus a `fingerprint` and the `PARSER_VERSION` it was
//! written under. `kind` is the ecosystem (`cargo`, `npm`, `hex`, `swift`), `key` names the unit
//! (`serde@1.0.228` at its root file; an npm declaration file by the sha1 of its text, which is
//! the content-addressed case: the same file under any path, version or repository is one
//! entry), `fingerprint` is what the unit was built from (the size and mtime of every source file
//! the parse read, hashed). An entry whose fingerprint or parser version differs is a miss and is
//! replaced by the rebuilt one. Parsers changing what they extract bump `PARSER_VERSION`.
//!
//! **Retention.** `used_at` is touched when an entry is read (at most once a day per entry), and
//! `gc` (run by the retention pass with the repositories) drops entries nothing has read for
//! `MAX_IDLE` and those of another parser version: a package no live repository's view reaches is
//! never read, so it ages out, and a crate version that was replaced by the next release goes
//! with it. A rebuilt entry costs one parse, so aging out is never a correctness question.
//!
//! The payload is whatever the ecosystem encodes with `Enc` (a string table, a symbol table,
//! varints), zstd-compressed as a whole. Results are identical with and without the cache:
//! every decoder rebuilds the structure the parser built, and a payload that does not decode is a
//! miss.

use crate::pkgview::{PackageId, PkgKind, PkgSymbol};
use rusqlite::{params, Connection, OptionalExtension};
use sha1::{Digest, Sha1};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

/// Bump when any package extractor changes what it records (a new kind of symbol, a different
/// resolution of a re-export): older entries are then misses, and `gc` removes them.
pub const PARSER_VERSION: u32 = 1;

/// Bump when the table layout or the payload framing changes; a mismatch deletes the file.
const SCHEMA_VERSION: i64 = 1;

/// The file in the store root.
pub const FILE_NAME: &str = "packages.fdpkg";

/// How long an entry may go unread before `gc` drops it.
pub const MAX_IDLE: Duration = Duration::from_secs(30 * 24 * 3600);

/// A read refreshes `used_at` only when it is older than this, so a hot entry does not write.
const TOUCH_AFTER: i64 = 24 * 3600;

const ZSTD_LEVEL: i32 = 3;

/// The largest payload a row may claim once inflated, so a corrupt length cannot become a huge
/// allocation.
const MAX_PAYLOAD: u64 = 1 << 30;

const SCHEMA: &str = "
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE pkg (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,
    key TEXT NOT NULL,
    parser_version INTEGER NOT NULL,
    fingerprint TEXT NOT NULL,
    used_at INTEGER NOT NULL,
    -- Inflated payload length, so a reader can size its buffer and `status` can total them.
    raw_bytes INTEGER NOT NULL,
    data BLOB NOT NULL,
    UNIQUE (kind, key)
);
";

// ---- the file ------------------------------------------------------------------------------

struct Open {
    path: PathBuf,
    conn: Connection,
}

static STORE: Mutex<Option<Open>> = Mutex::new(None);
static DIR: Mutex<Option<PathBuf>> = Mutex::new(None);

/// Keep parsed packages in `<dir>/packages.fdpkg` for this process (`None`: parse every time, as
/// before). The daemon points it at its store root; a library user or test that never calls this
/// gets no persistence, and nothing is written.
pub fn set_dir(dir: Option<&Path>) {
    *STORE.lock().unwrap() = None;
    *DIR.lock().unwrap() = dir.map(Path::to_path_buf);
}

/// The path of the cache file, if persistence is on.
pub fn path() -> Option<PathBuf> {
    DIR.lock().unwrap().as_ref().map(|d| d.join(FILE_NAME))
}

fn now() -> i64 {
    SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn remove_files(path: &Path) {
    for suffix in ["", "-wal", "-shm"] {
        let mut p = path.as_os_str().to_owned();
        p.push(suffix);
        let _ = std::fs::remove_file(PathBuf::from(p));
    }
}

fn open_file(path: &Path) -> rusqlite::Result<Connection> {
    let existed = path.exists();
    let conn = Connection::open(path)?;
    conn.busy_timeout(Duration::from_secs(5))?;
    if existed {
        let found = conn.query_row("SELECT value FROM meta WHERE key = 'schema_version'", [], |r| r.get::<_, String>(0)).optional();
        match found {
            Ok(Some(v)) if v.parse::<i64>() == Ok(SCHEMA_VERSION) => {}
            // No such table, no version, or another one: not a file of this layout.
            Ok(_) => return Err(rusqlite::Error::InvalidQuery),
            Err(rusqlite::Error::SqliteFailure(_, Some(m))) if m.contains("no such table") => return Err(rusqlite::Error::InvalidQuery),
            Err(e) => return Err(e),
        }
    } else {
        conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
    }
    conn.pragma_update(None, "journal_mode", "WAL")?;
    // A burst of writes is a few MB: fold the log back early and keep the file near the data.
    conn.pragma_update(None, "wal_autocheckpoint", 100)?;
    conn.pragma_update(None, "journal_size_limit", 1 << 20)?;
    conn.pragma_update(None, "synchronous", "NORMAL")?;
    if !existed {
        conn.execute_batch(SCHEMA)?;
        conn.execute("INSERT INTO meta VALUES ('schema_version', ?1)", params![SCHEMA_VERSION.to_string()])?;
    }
    Ok(conn)
}

fn is_stale(e: &rusqlite::Error) -> bool {
    use rusqlite::ErrorCode::{DatabaseCorrupt, NotADatabase};
    match e {
        rusqlite::Error::InvalidQuery => true, // `open_file`'s mark for another schema version
        rusqlite::Error::SqliteFailure(f, _) => matches!(f.code, NotADatabase | DatabaseCorrupt),
        _ => false,
    }
}

/// Run `f` on the open file, opening it first; an old-schema or damaged file is deleted and
/// recreated once. `None` when persistence is off or the file cannot be opened.
fn with_conn<T>(f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> Option<T> {
    let path = path()?;
    let mut g = STORE.lock().unwrap();
    if g.as_ref().is_none_or(|o| o.path != path) {
        let _ = std::fs::create_dir_all(path.parent()?);
        // Only a file that is not ours (an old schema, not a database, corrupt) is replaced; a
        // busy or unwritable one is left alone and the cache sits this call out.
        let conn = open_file(&path).or_else(|e| if is_stale(&e) {
            remove_files(&path);
            open_file(&path)
        } else {
            Err(e)
        });
        *g = Some(Open { path: path.clone(), conn: conn.ok()? });
    }
    f(&g.as_ref()?.conn).ok()
}

// ---- reading and writing entries -------------------------------------------------------------

fn compress(raw: &[u8]) -> Vec<u8> {
    zstd::bulk::compress(raw, ZSTD_LEVEL).unwrap_or_else(|_| raw.to_vec())
}

/// The entry `(kind, key)` if it was written for `fingerprint` by this parser version.
fn get(kind: &str, key: &str, fingerprint: &str) -> Option<Vec<u8>> {
    let t = now();
    let (raw_len, data, id, used) = with_conn(|c| {
        c.query_row(
            "SELECT raw_bytes, data, id, used_at FROM pkg WHERE kind = ?1 AND key = ?2 AND parser_version = ?3 AND fingerprint = ?4",
            params![kind, key, PARSER_VERSION, fingerprint],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?)),
        )
        .optional()
    })??;
    if used < t - TOUCH_AFTER {
        with_conn(|c| c.execute("UPDATE pkg SET used_at = ?1 WHERE id = ?2", params![t, id]));
    }
    if raw_len < 0 || raw_len as u64 > MAX_PAYLOAD {
        return None;
    }
    if data.len() as i64 == raw_len {
        return Some(data); // stored uncompressed (compression did not apply)
    }
    zstd::bulk::decompress(&data, raw_len as usize).ok()
}

fn put(kind: &str, key: &str, fingerprint: &str, raw: &[u8]) -> Option<u64> {
    let z = compress(raw);
    let stored = if z.len() < raw.len() { z } else { raw.to_vec() };
    let n = stored.len() as u64;
    with_conn(|c| {
        c.execute(
            "INSERT INTO pkg (kind, key, parser_version, fingerprint, used_at, raw_bytes, data) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT (kind, key) DO UPDATE SET parser_version = ?3, fingerprint = ?4, used_at = ?5, raw_bytes = ?6, data = ?7",
            params![kind, key, PARSER_VERSION, fingerprint, now(), raw.len() as i64, stored],
        )
    })?;
    Some(n)
}

// ---- the cached-or-built entry point -----------------------------------------------------------

/// What the cache did for one kind in this process.
#[derive(Debug, Clone, Default)]
pub struct KindStats {
    pub hits: u64,
    pub misses: u64,
    /// Microseconds reading and decoding hits.
    pub load_us: u64,
    /// Microseconds parsing misses.
    pub build_us: u64,
    /// Microseconds encoding and writing misses.
    pub store_us: u64,
    /// Stored (compressed) bytes written.
    pub written: u64,
    /// Estimated heap bytes of the views of this kind held by the process.
    pub heap: u64,
}

static KINDS: Mutex<BTreeMap<&'static str, KindStats>> = Mutex::new(BTreeMap::new());

fn note(kind: &'static str, f: impl FnOnce(&mut KindStats)) {
    f(KINDS.lock().unwrap().entry(kind).or_default());
}

/// A view of `kind` now held by the process, `bytes` of heap (an estimate: struct sizes and
/// string lengths). Package views are never evicted, so this only grows.
pub fn charge(kind: &'static str, bytes: usize) {
    note(kind, |s| s.heap += bytes as u64);
}

/// Forget the heap charged for views (their owner dropped them; see `pkgview::forget_loaded`).
pub fn reset_heap() {
    KINDS.lock().unwrap().values_mut().for_each(|s| s.heap = 0);
}

/// Estimated heap bytes of every package view the process holds.
pub fn heap_bytes() -> u64 {
    KINDS.lock().unwrap().values().map(|s| s.heap).sum()
}

/// Per-kind figures for `status`.
pub fn kind_stats() -> BTreeMap<&'static str, KindStats> {
    KINDS.lock().unwrap().clone()
}

/// The unit `(kind, key)`: decoded from the cache when an entry for `fingerprint` exists,
/// otherwise built (`build` is the parse) and written back (`encode`). A payload `decode` rejects
/// counts as a miss. With persistence off this is `build`.
pub fn cached<T>(
    kind: &'static str,
    key: &str,
    fingerprint: &str,
    decode: impl FnOnce(&[u8]) -> Option<T>,
    build: impl FnOnce() -> Option<T>,
    encode: impl FnOnce(&T) -> Option<Vec<u8>>,
) -> Option<T> {
    let on = path().is_some();
    if on {
        let t = Instant::now();
        if let Some(v) = get(kind, key, fingerprint).and_then(|raw| decode(&raw)) {
            note(kind, |s| {
                s.hits += 1;
                s.load_us += t.elapsed().as_micros() as u64;
            });
            return Some(v);
        }
    }
    let t = Instant::now();
    let v = build()?;
    let built = t.elapsed();
    let mut stored = 0;
    if on {
        let t = Instant::now();
        stored = encode(&v).and_then(|raw| put(kind, key, fingerprint, &raw)).unwrap_or(0);
        let spent = t.elapsed();
        note(kind, |s| s.store_us += spent.as_micros() as u64);
    }
    note(kind, |s| {
        s.misses += 1;
        s.build_us += built.as_micros() as u64;
        s.written += stored;
    });
    Some(v)
}

// ---- retention ---------------------------------------------------------------------------------

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GcStats {
    /// Entries dropped: unread for `max_idle`, or of another parser version.
    pub dropped: usize,
    /// Entries left, and the bytes the file occupies.
    pub kept: usize,
    pub bytes: u64,
}

/// Drop entries nothing has read for `max_idle` and those of another parser version, then return
/// their pages to the filesystem.
pub fn gc(max_idle: Duration) -> GcStats {
    let cutoff = now() - max_idle.as_secs() as i64;
    let dropped = with_conn(|c| c.execute("DELETE FROM pkg WHERE used_at < ?1 OR parser_version <> ?2", params![cutoff, PARSER_VERSION])).unwrap_or(0);
    if dropped > 0 {
        with_conn(|c| {
            c.pragma_update(None, "incremental_vacuum", 0)?;
            c.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        });
    }
    let kept = with_conn(|c| c.query_row("SELECT count(*) FROM pkg", [], |r| r.get::<_, i64>(0))).unwrap_or(0) as usize;
    GcStats { dropped, kept, bytes: file_bytes() }
}

/// `(entries, stored bytes)` in the file.
pub fn entries() -> (usize, u64) {
    with_conn(|c| c.query_row("SELECT count(*), coalesce(sum(length(data)), 0) FROM pkg", [], |r| Ok((r.get::<_, i64>(0)? as usize, r.get::<_, i64>(1)? as u64)))).unwrap_or((0, 0))
}

/// Bytes the file occupies on disk: main file plus WAL.
pub fn file_bytes() -> u64 {
    let Some(p) = path() else { return 0 };
    ["", "-wal"]
        .iter()
        .map(|s| {
            let mut q = p.as_os_str().to_owned();
            q.push(s);
            std::fs::metadata(PathBuf::from(q)).map(|m| m.len()).unwrap_or(0)
        })
        .sum()
}

// ---- fingerprints -------------------------------------------------------------------------------

/// `(size, mtime in nanoseconds)` of a file; `None` when it cannot be read.
pub fn stat_sig(p: &Path) -> Option<(u64, i64)> {
    let m = std::fs::metadata(p).ok()?;
    let t = m.modified().ok()?.duration_since(SystemTime::UNIX_EPOCH).ok()?;
    Some((m.len(), t.as_nanos() as i64))
}

/// A short hex digest of `parts`, for keys and fingerprints.
pub fn digest<I: IntoIterator<Item = S>, S: AsRef<[u8]>>(parts: I) -> String {
    let mut h = Sha1::new();
    for p in parts {
        h.update((p.as_ref().len() as u64).to_le_bytes());
        h.update(p.as_ref());
    }
    h.finalize().iter().take(10).map(|b| format!("{b:02x}")).collect()
}

/// The fingerprint of every file under `paths` (a file, or a directory walked without following
/// links): path, size and mtime of each, in path order. `None` when something is unreadable.
pub fn tree_fingerprint(paths: &[&Path]) -> Option<String> {
    let mut rows: Vec<String> = Vec::new();
    fn walk(p: &Path, rows: &mut Vec<String>) -> Option<()> {
        let meta = std::fs::symlink_metadata(p).ok()?;
        if meta.is_dir() {
            let mut kids: Vec<PathBuf> = std::fs::read_dir(p).ok()?.flatten().map(|e| e.path()).collect();
            kids.sort();
            for k in kids {
                walk(&k, rows)?;
            }
        } else {
            let (size, mtime) = stat_sig(p)?;
            rows.push(format!("{}\0{size}\0{mtime}", p.display()));
        }
        Some(())
    }
    for p in paths {
        walk(p, &mut rows)?;
    }
    Some(digest(rows))
}

// ---- the payload codec ----------------------------------------------------------------------------

/// `PackageId::manager` is a `&'static str`; the ones a payload may name.
pub fn manager_str(s: &str) -> Option<&'static str> {
    ["elm", "npm", "cargo", "elixir", "hex", "git", "swift-sdk", "swiftpm"].into_iter().find(|m| *m == s)
}

/// Writes one payload: varints and interned strings, then the symbols they point to. `finish`
/// frames it as `strings | symbols | body`.
pub struct Enc {
    package: PackageId,
    body: Vec<u8>,
    str_ids: HashMap<String, u32>,
    strs: Vec<String>,
    sym_ids: HashMap<*const PkgSymbol, u32>,
    /// Per symbol: module id, name id, kind code, signature id plus one (0: none).
    syms: Vec<[u64; 4]>,
    ok: bool,
}

fn put_varint(out: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        out.push((v as u8) | 0x80);
        v >>= 7;
    }
    out.push(v as u8);
}

impl Enc {
    /// `package` is the id every symbol written must carry (a symbol of another package makes
    /// `finish` refuse, rather than silently re-home it).
    pub fn new(package: &PackageId) -> Enc {
        Enc { package: package.clone(), body: Vec::new(), str_ids: HashMap::new(), strs: Vec::new(), sym_ids: HashMap::new(), syms: Vec::new(), ok: true }
    }

    pub fn u(&mut self, v: u64) {
        put_varint(&mut self.body, v);
    }

    pub fn b(&mut self, v: bool) {
        self.u(v as u64);
    }

    fn intern(&mut self, s: &str) -> u32 {
        if let Some(i) = self.str_ids.get(s) {
            return *i;
        }
        let i = self.strs.len() as u32;
        self.strs.push(s.to_string());
        self.str_ids.insert(s.to_string(), i);
        i
    }

    pub fn s(&mut self, s: &str) {
        let id = self.intern(s);
        self.u(id as u64);
    }

    /// `None` is 0, `Some(s)` is the string's id plus one.
    pub fn opt_s(&mut self, s: Option<&str>) {
        let id = s.map_or(0, |s| self.intern(s) as u64 + 1);
        self.u(id);
    }

    /// A symbol, as an index into the payload's symbol table. Symbols are shared by `Arc` in the
    /// views, and stay shared after decoding.
    pub fn sym(&mut self, s: &Arc<PkgSymbol>) {
        if *s.package != self.package {
            self.ok = false;
        }
        let key = Arc::as_ptr(s);
        let id = match self.sym_ids.get(&key) {
            Some(i) => *i,
            None => {
                let row = [self.intern(&s.module) as u64, self.intern(&s.name) as u64, s.kind.code() as u64, s.signature.as_deref().map_or(0, |g| self.intern(g) as u64 + 1)];
                let i = self.syms.len() as u32;
                self.syms.push(row);
                self.sym_ids.insert(key, i);
                i
            }
        };
        self.u(id as u64);
    }

    /// The framed payload, or `None` when a symbol belonged to another package.
    pub fn finish(self) -> Option<Vec<u8>> {
        if !self.ok {
            return None;
        }
        let mut out = Vec::with_capacity(self.body.len() + 1024);
        put_varint(&mut out, self.strs.len() as u64);
        for s in &self.strs {
            put_varint(&mut out, s.len() as u64);
            out.extend_from_slice(s.as_bytes());
        }
        put_varint(&mut out, self.syms.len() as u64);
        for row in &self.syms {
            for v in row {
                put_varint(&mut out, *v);
            }
        }
        out.extend_from_slice(&self.body);
        Some(out)
    }
}

struct Cursor<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl Cursor<'_> {
    fn u(&mut self) -> Option<u64> {
        let mut v = 0u64;
        for shift in (0..64).step_by(7) {
            let b = *self.buf.get(self.pos)?;
            self.pos += 1;
            v |= u64::from(b & 0x7f) << shift;
            if b & 0x80 == 0 {
                return Some(v);
            }
        }
        None
    }
}

/// Reads a payload written by `Enc`. Every accessor returns `None` on a short or inconsistent
/// payload, which the caller treats as a miss.
pub struct Dec<'a> {
    buf: &'a [u8],
    pos: usize,
    strs: Vec<Arc<str>>,
    syms: Vec<Arc<PkgSymbol>>,
    pub package: Arc<PackageId>,
}

impl<'a> Dec<'a> {
    pub fn new(buf: &'a [u8], package: Arc<PackageId>) -> Option<Dec<'a>> {
        let mut d = Dec { buf, pos: 0, strs: Vec::new(), syms: Vec::new(), package };
        let n = d.count()?;
        let mut strs = Vec::with_capacity(n);
        for _ in 0..n {
            let len = d.u()? as usize;
            let end = d.pos.checked_add(len).filter(|e| *e <= buf.len())?;
            strs.push(Arc::<str>::from(std::str::from_utf8(&buf[d.pos..end]).ok()?));
            d.pos = end;
        }
        d.strs = strs;
        let n = d.count()?;
        let mut syms = Vec::with_capacity(n);
        for _ in 0..n {
            let module = d.arc()?;
            let name = d.str()?.to_string();
            let kind = PkgKind::from_code(d.u()? as u8)?;
            let signature = d.opt_s()?;
            syms.push(Arc::new(PkgSymbol { package: d.package.clone(), module, name, kind, signature }));
        }
        d.syms = syms;
        Some(d)
    }

    pub fn u(&mut self) -> Option<u64> {
        let mut c = Cursor { buf: self.buf, pos: self.pos };
        let v = c.u()?;
        self.pos = c.pos;
        Some(v)
    }

    /// A count of items that each take at least one more byte, so it cannot exceed what is left.
    pub fn count(&mut self) -> Option<usize> {
        let n = self.u()? as usize;
        (n <= self.buf.len().saturating_sub(self.pos)).then_some(n)
    }

    pub fn b(&mut self) -> Option<bool> {
        Some(self.u()? != 0)
    }

    pub fn arc(&mut self) -> Option<Arc<str>> {
        let i = self.u()? as usize;
        self.strs.get(i).cloned()
    }

    pub fn str(&mut self) -> Option<&str> {
        let i = self.u()? as usize;
        self.strs.get(i).map(|s| &**s)
    }

    pub fn string(&mut self) -> Option<String> {
        self.str().map(String::from)
    }

    pub fn opt_s(&mut self) -> Option<Option<String>> {
        match self.u()? {
            0 => Some(None),
            i => self.strs.get(i as usize - 1).map(|s| Some(s.to_string())),
        }
    }

    pub fn sym(&mut self) -> Option<Arc<PkgSymbol>> {
        let i = self.u()? as usize;
        self.syms.get(i).cloned()
    }

    /// The payload must be read to its end: trailing bytes mean a different layout.
    pub fn end(&self) -> bool {
        self.pos == self.buf.len()
    }
}

/// Bytes a `String`/`Arc<str>` of `len` costs on the heap, with the allocator's rounding.
pub fn heap_str(len: usize) -> usize {
    (len + 16).next_multiple_of(16)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::MutexGuard;

    /// The cache directory is process-wide: tests that use it run one at a time.
    fn serial(dir: &Path) -> MutexGuard<'static, ()> {
        static L: Mutex<()> = Mutex::new(());
        let g = L.lock().unwrap_or_else(|e| e.into_inner());
        set_dir(Some(dir));
        g
    }

    fn pkg() -> PackageId {
        PackageId { manager: "cargo", name: "demo".into(), version: "1.0.0".into() }
    }

    fn sym(module: &str, name: &str, sig: Option<&str>) -> Arc<PkgSymbol> {
        Arc::new(PkgSymbol { package: Arc::new(pkg()), module: Arc::from(module), name: name.into(), kind: PkgKind::Method, signature: sig.map(String::from) })
    }

    #[test]
    fn payloads_round_trip_with_shared_symbols() {
        let a = sym("m::T", "new", Some("fn new() -> T"));
        let b = sym("m", "T", None);
        let mut e = Enc::new(&pkg());
        e.sym(&a);
        e.sym(&b);
        e.sym(&a);
        e.s("hello");
        e.opt_s(None);
        e.opt_s(Some("hello"));
        e.u(u64::MAX);
        let raw = e.finish().unwrap();
        let mut d = Dec::new(&raw, Arc::new(pkg())).unwrap();
        let (x, y, z) = (d.sym().unwrap(), d.sym().unwrap(), d.sym().unwrap());
        assert!(Arc::ptr_eq(&x, &z) && !Arc::ptr_eq(&x, &y), "a symbol shared in memory stays shared");
        assert_eq!((x.module.as_ref(), x.name.as_str(), x.kind, x.signature.as_deref()), ("m::T", "new", PkgKind::Method, Some("fn new() -> T")));
        assert_eq!(y.signature, None);
        assert_eq!(d.string().as_deref(), Some("hello"));
        assert_eq!(d.opt_s(), Some(None));
        assert_eq!(d.opt_s(), Some(Some("hello".to_string())));
        assert_eq!(d.u(), Some(u64::MAX));
        assert!(d.end());
    }

    #[test]
    fn a_symbol_of_another_package_is_not_written_and_damage_is_not_read() {
        let foreign = Arc::new(PkgSymbol { package: Arc::new(PackageId { manager: "cargo", name: "other".into(), version: "1".into() }), module: Arc::from(""), name: "x".into(), kind: PkgKind::Function, signature: None });
        let mut e = Enc::new(&pkg());
        e.sym(&foreign);
        assert!(e.finish().is_none());

        let mut e = Enc::new(&pkg());
        e.sym(&sym("m", "f", None));
        let raw = e.finish().unwrap();
        for cut in 0..raw.len() {
            let ok = Dec::new(&raw[..cut], Arc::new(pkg())).and_then(|mut d| d.sym().filter(|_| d.end()));
            assert!(ok.is_none(), "a payload cut at {cut} of {} must not decode", raw.len());
        }
        assert!(Dec::new(&[0xff; 12], Arc::new(pkg())).is_none());
    }

    #[test]
    fn kind_codes_round_trip() {
        for k in PkgKind::ALL {
            assert_eq!(PkgKind::from_code(k.code()), Some(k));
        }
        assert_eq!(PkgKind::from_code(200), None);
    }

    fn run(kind: &'static str, key: &str, fp: &str, builds: &std::cell::Cell<u32>) -> Option<String> {
        cached(
            kind,
            key,
            fp,
            |raw| String::from_utf8(raw.to_vec()).ok(),
            || {
                builds.set(builds.get() + 1);
                Some(format!("built for {fp}"))
            },
            |v| Some(v.clone().into_bytes()),
        )
    }

    #[test]
    fn a_unit_is_built_once_and_rebuilt_when_its_fingerprint_changes() {
        let dir = tempfile::tempdir().unwrap();
        let _g = serial(dir.path());
        let builds = std::cell::Cell::new(0);
        assert_eq!(run("t", "a", "v1", &builds).as_deref(), Some("built for v1"));
        assert_eq!(run("t", "a", "v1", &builds).as_deref(), Some("built for v1"));
        assert_eq!(builds.get(), 1, "the second request was a hit");
        assert_eq!(run("t", "a", "v2", &builds).as_deref(), Some("built for v2"));
        assert_eq!(builds.get(), 2, "a source changed: rebuilt");
        assert_eq!(run("t", "a", "v2", &builds).as_deref(), Some("built for v2"));
        assert_eq!(builds.get(), 2, "and the rebuilt entry replaced the old one");
        assert_eq!(entries().0, 1);
        // Another key is another unit; a payload the decoder rejects is rebuilt, not trusted.
        run("t", "b", "v1", &builds);
        assert_eq!(builds.get(), 3);
        let rejected = cached("t", "b", "v1", |_| None::<String>, || Some("fresh".to_string()), |v| Some(v.clone().into_bytes()));
        assert_eq!(rejected.as_deref(), Some("fresh"));
        set_dir(None);
    }

    #[test]
    fn without_a_directory_nothing_is_written_and_everything_is_built() {
        let _g = serial(Path::new("/nonexistent-never-created"));
        set_dir(None);
        let builds = std::cell::Cell::new(0);
        run("t", "a", "v1", &builds);
        run("t", "a", "v1", &builds);
        assert_eq!(builds.get(), 2);
        assert_eq!(entries(), (0, 0));
    }

    #[test]
    fn a_new_parser_version_invalidates_and_gc_drops_what_nothing_reads() {
        let dir = tempfile::tempdir().unwrap();
        let _g = serial(dir.path());
        let builds = std::cell::Cell::new(0);
        for key in ["fresh", "idle", "old-parser"] {
            run("t", key, "v1", &builds);
        }
        assert_eq!(builds.get(), 3);
        // "idle" was last read 40 days ago; "old-parser" was written by another parser version.
        let c = Connection::open(path().unwrap()).unwrap();
        c.execute("UPDATE pkg SET used_at = ?1 WHERE key = 'idle'", params![now() - 40 * 24 * 3600]).unwrap();
        c.execute("UPDATE pkg SET parser_version = ?1 WHERE key = 'old-parser'", params![PARSER_VERSION + 1]).unwrap();
        drop(c);
        // The old-parser entry is a miss to this build before gc ever runs.
        run("t", "old-parser", "v1", &builds);
        assert_eq!(builds.get(), 4, "another parser version's entry is not served");
        let g = gc(MAX_IDLE);
        assert_eq!((g.dropped, g.kept), (1, 2), "only the idle entry goes; the rewritten one is current");
        let c = Connection::open(path().unwrap()).unwrap();
        c.execute("UPDATE pkg SET parser_version = ?1 WHERE key = 'fresh'", params![PARSER_VERSION + 1]).unwrap();
        drop(c);
        assert_eq!(gc(MAX_IDLE).dropped, 1, "an entry of another parser version is collected");
        assert_eq!(entries().0, 1);
        set_dir(None);
    }

    #[test]
    fn an_unreadable_file_is_replaced_and_a_read_does_not_write_twice_a_day() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(FILE_NAME), b"not a database at all, just text").unwrap();
        let _g = serial(dir.path());
        let builds = std::cell::Cell::new(0);
        run("t", "a", "v1", &builds);
        run("t", "a", "v1", &builds);
        assert_eq!(builds.get(), 1, "the damaged file was replaced and then used");
        let used = |c: &Connection| c.query_row("SELECT used_at FROM pkg", [], |r| r.get::<_, i64>(0)).unwrap();
        let c = Connection::open(path().unwrap()).unwrap();
        c.execute("UPDATE pkg SET used_at = 1000", []).unwrap();
        run("t", "a", "v1", &builds);
        assert!(used(&c) > 1000, "a read of an entry unread for a day refreshes it");
        let touched = used(&c);
        c.execute("UPDATE pkg SET used_at = ?1", params![touched - 60]).unwrap();
        run("t", "a", "v1", &builds);
        assert_eq!(used(&c), touched - 60, "but not one read this hour");
        set_dir(None);
    }

    #[test]
    fn a_file_of_another_schema_is_replaced_but_a_busy_one_is_not() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join(FILE_NAME);
        let c = Connection::open(&file).unwrap();
        c.execute_batch("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL); INSERT INTO meta VALUES ('schema_version', '0');").unwrap();
        drop(c);
        let _g = serial(dir.path());
        let builds = std::cell::Cell::new(0);
        run("t", "a", "v1", &builds);
        run("t", "a", "v1", &builds);
        assert_eq!(builds.get(), 1, "the old layout was replaced by this one, then used");

        // Only a file that is not ours is replaced: a busy or unwritable one keeps its contents.
        let failure = |code| rusqlite::Error::SqliteFailure(rusqlite::ffi::Error::new(code), None);
        assert!(!is_stale(&failure(rusqlite::ffi::SQLITE_BUSY)) && !is_stale(&failure(rusqlite::ffi::SQLITE_READONLY)) && !is_stale(&failure(rusqlite::ffi::SQLITE_IOERR)));
        assert!(is_stale(&failure(rusqlite::ffi::SQLITE_NOTADB)) && is_stale(&failure(rusqlite::ffi::SQLITE_CORRUPT)) && is_stale(&rusqlite::Error::InvalidQuery));
        set_dir(None);
    }

    #[test]
    fn tree_fingerprints_follow_content_metadata() {
        let dir = tempfile::tempdir().unwrap();
        let (a, b) = (dir.path().join("a.txt"), dir.path().join("sub/b.txt"));
        std::fs::create_dir_all(dir.path().join("sub")).unwrap();
        std::fs::write(&a, "one").unwrap();
        std::fs::write(&b, "two").unwrap();
        let before = tree_fingerprint(&[dir.path()]).unwrap();
        assert_eq!(tree_fingerprint(&[dir.path()]).unwrap(), before);
        std::fs::write(&b, "three").unwrap();
        assert_ne!(tree_fingerprint(&[dir.path()]).unwrap(), before, "a file of another size");
        assert!(tree_fingerprint(&[&dir.path().join("missing")]).is_none());
    }
}
