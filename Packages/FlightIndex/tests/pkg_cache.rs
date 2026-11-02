//! The persistent cache of parsed package sources (`pkgstore`): a process that starts on a store
//! that already holds a crate's parse loads it instead of parsing, gives the answers the parse
//! gave, parses again when the sources or the parser changed, and lets the retention pass drop
//! what nothing reads. A restart is simulated by `pkgview::forget_loaded` (the process caches
//! are what a restart loses) and a new `Engine` on the same store directory.
mod common;
use common::*;
use flightindex::engine::Engine;
use flightindex::graph::ViewGraph;
use flightindex::pkgstore;
use flightindex::pkgview;
use flightindex::retention;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};

const CRATE_LIB: &str = "pub mod value;\npub use value::Value;\n\n#[macro_export]\nmacro_rules! json {\n    ($($t:tt)*) => { $crate::Value::Null };\n}\n";
const CRATE_VALUE: &str = "pub enum Value {\n    Null,\n    Bool(bool),\n}\n\nimpl Value {\n    pub fn is_null(&self) -> bool {\n        true\n    }\n}\n";
const OTHER_LIB: &str = "pub fn other() {}\n";

const CARGO_TOML: &str = "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n\n[dependencies]\nminijson = \"1\"\nother = \"2\"\n";
const CARGO_LOCK: &str = r#"version = 4

[[package]]
name = "app"
version = "0.1.0"
dependencies = [
 "minijson",
 "other",
]

[[package]]
name = "minijson"
version = "1.2.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "0000"

[[package]]
name = "other"
version = "2.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
checksum = "0000"
"#;
const MAIN: &str = "use minijson::Value;\n\nfn main() {\n    let v: Value = minijson::json!(1);\n    let n = Value::Null;\n    minijson::value::added();\n    other::other();\n}\n";

/// The fake registry, written once; the tests that edit it do so on their own copy.
fn registry() -> PathBuf {
    static R: OnceLock<PathBuf> = OnceLock::new();
    R.get_or_init(|| fresh_home(tempfile::tempdir().unwrap().keep())).clone()
}

fn fresh_home(dir: PathBuf) -> PathBuf {
    let reg = dir.join("cargo-home/registry/src/index.example-0000");
    write(&reg, "minijson-1.2.0/Cargo.toml", "[package]\nname = \"minijson\"\nversion = \"1.2.0\"\n");
    write(&reg, "minijson-1.2.0/src/lib.rs", CRATE_LIB);
    write(&reg, "minijson-1.2.0/src/value.rs", CRATE_VALUE);
    write(&reg, "other-2.0.0/Cargo.toml", "[package]\nname = \"other\"\nversion = \"2.0.0\"\n");
    write(&reg, "other-2.0.0/src/lib.rs", OTHER_LIB);
    dir.join("cargo-home")
}

/// The cache locations are process-wide: tests take turns.
fn serial(cargo_home: &Path) -> MutexGuard<'static, ()> {
    static L: Mutex<()> = Mutex::new(());
    let g = L.lock().unwrap_or_else(|e| e.into_inner());
    pkgview::cargo::set_cargo_home(Some(cargo_home.to_path_buf()));
    pkgview::cargo::set_rust_src(Some(None));
    pkgview::forget_loaded();
    g
}

fn project() -> Repo {
    let r = init_repo();
    write(&r.root, "Cargo.toml", CARGO_TOML);
    write(&r.root, "Cargo.lock", CARGO_LOCK);
    write(&r.root, "src/main.rs", MAIN);
    commit_all(&r.root, "init");
    r
}

/// What every reference of `src/main.rs` resolved to: name, line, confidence, package symbol.
type Answers = Vec<(String, u32, String, Option<String>)>;

fn answers(store: &Path, repo: &Repo) -> (Engine, Answers) {
    answers_with(store, repo, true)
}

fn answers_with(store: &Path, repo: &Repo, persist: bool) -> (Engine, Answers) {
    let e = Engine::open(store).unwrap();
    if !persist {
        pkgstore::set_dir(None);
    }
    let v = e.view_for_path(&repo.root).unwrap();
    e.build(&v, &[], |_| {}).unwrap();
    let g: Arc<ViewGraph> = e.graph(&v).unwrap();
    let f = g.file_idx(Path::new("src/main.rs")).unwrap();
    let res = g.resolution(f);
    let mut out: Vec<_> = g
        .file(f)
        .facts
        .refs
        .iter()
        .zip(&res.refs)
        .enumerate()
        .map(|(i, (fr, rr))| (g.name(fr.name).to_string(), fr.line, format!("{:?}", rr.confidence), g.package_target(f, i as u32).map(|s| s.display())))
        .collect();
    out.sort();
    (e, out)
}

/// `(hits, misses)` of one kind so far in this process.
fn counts(kind: &str) -> (u64, u64) {
    pkgstore::kind_stats().get(kind).map_or((0, 0), |s| (s.hits, s.misses))
}

fn sql(store: &Path, statement: &str) {
    let c = rusqlite::Connection::open(store.join(pkgstore::FILE_NAME)).unwrap();
    c.execute(statement, []).unwrap();
}

#[test]
fn a_restart_loads_the_crates_it_parsed_before_and_answers_the_same() {
    let _s = serial(&registry());
    let r = project();
    let store = tempfile::tempdir().unwrap();

    // The reference: what parsing alone answers.
    let (_ref, reference) = answers_with(&store.path().join("reference"), &r, false);
    assert!(!store.path().join("reference").join(pkgstore::FILE_NAME).exists());
    pkgview::forget_loaded();
    let before = counts("cargo");

    let (_e, cold) = answers(&store.path().join("s"), &r);
    let (h, m) = counts("cargo");
    assert_eq!(h, before.0, "nothing to load on a fresh store");
    assert!(m > before.1, "the crates were parsed");
    assert!(pkgstore::entries().0 >= 2, "and kept: minijson and other");
    assert!(cold.iter().any(|(n, _, c, p)| n == "Null" && c == "Package" && p.as_deref() == Some("minijson@1.2.0 value::Value::Null")), "{cold:?}");

    // A restart: the same store directory, nothing in memory.
    pkgview::forget_loaded();
    let (_e2, warm) = answers(&store.path().join("s"), &r);
    let (h2, m2) = counts("cargo");
    assert_eq!(m2, m, "no crate was parsed again");
    assert!(h2 >= h + 2, "both crates came from the store: {h} -> {h2}");
    assert_eq!(cold, reference, "a parse that is also written down answers as it did");
    assert_eq!(warm, cold, "the same references resolve to the same symbols");
    assert!(pkgstore::heap_bytes() > 0, "loaded views are counted as package heap");
}

#[test]
fn a_changed_source_is_parsed_again_and_the_new_item_is_seen() {
    let home = fresh_home(tempfile::tempdir().unwrap().keep());
    let _s = serial(&home);
    let r = project();
    let store = tempfile::tempdir().unwrap();
    let (_e, cold) = answers(store.path(), &r);
    let added = |a: &[(String, u32, String, Option<String>)]| a.iter().find(|(n, ..)| n == "added").cloned().unwrap();
    assert_eq!(added(&cold).3, None, "no such item yet");

    let value = home.join("registry/src/index.example-0000/minijson-1.2.0/src/value.rs");
    std::fs::write(&value, format!("{CRATE_VALUE}\npub fn added() {{}}\n")).unwrap();
    pkgview::forget_loaded();
    let (h, m) = counts("cargo");
    let (_e2, edited) = answers(store.path(), &r);
    let (h2, m2) = counts("cargo");
    assert_eq!(m2, m + 1, "minijson changed on disk: parsed again");
    assert_eq!(h2, h + 1, "other did not: loaded");
    assert_eq!(added(&edited).3.as_deref(), Some("minijson@1.2.0 value::added"));

    // The rebuilt entry replaced the old one: the next restart loads it.
    pkgview::forget_loaded();
    let (_e3, again) = answers(store.path(), &r);
    assert_eq!(counts("cargo").1, m2, "parsed once for the edit");
    assert_eq!(again, edited);
}

#[test]
fn a_new_parser_version_is_never_served_and_the_retention_pass_collects_it() {
    let _s = serial(&registry());
    let r = project();
    let store = tempfile::tempdir().unwrap();
    let (_e, cold) = answers(store.path(), &r);
    let entries = pkgstore::entries().0;
    assert!(entries >= 2);

    // Written by some other parser version.
    sql(store.path(), &format!("UPDATE pkg SET parser_version = {}", pkgstore::PARSER_VERSION + 1));
    pkgview::forget_loaded();
    let (_, m) = counts("cargo");
    let (e2, warm) = answers(store.path(), &r);
    assert_eq!(counts("cargo").1, m + 2, "every crate was parsed again");
    assert_eq!(warm, cold);
    assert_eq!(pkgstore::entries().0, entries, "and each entry was rewritten for this parser, not added");

    // Entries nothing has read for longer than the retention window go with the collection; the
    // ones in use stay.
    sql(store.path(), "UPDATE pkg SET used_at = 1 WHERE key LIKE 'other@%'");
    let report = retention::collect(&e2, &|_| {});
    assert_eq!(report.packages_dropped, 1, "{}", report.summary());
    assert_eq!(pkgstore::entries().0, entries - 1);
    assert!(report.to_json()["packages_dropped"] == 1);
    pkgview::forget_loaded();
    let (h, m) = counts("cargo");
    let (_e3, after) = answers(store.path(), &r);
    assert_eq!(counts("cargo"), (h + 1, m + 1), "minijson loaded, the collected `other` parsed again");
    assert_eq!(after, cold);
}

#[test]
fn without_a_store_nothing_is_cached() {
    let _s = serial(&registry());
    let r = project();
    let store = tempfile::tempdir().unwrap();
    let e = Engine::open(store.path()).unwrap();
    pkgstore::set_dir(None);
    let v = e.view_for_path(&r.root).unwrap();
    e.build(&v, &[], |_| {}).unwrap();
    e.graph(&v).unwrap();
    assert!(!store.path().join(pkgstore::FILE_NAME).exists());
}

/// core pulls a module in from outside its source directory (as it does stdarch): that module is a
/// crate view of its own, remembered with the crate that declares it.
#[test]
fn a_detached_module_of_the_sysroot_is_restored_with_its_crate() {
    let _s = serial(&registry());
    let dir = tempfile::tempdir().unwrap().keep();
    write(&dir, "library/core/src/lib.rs", "pub mod arch;\n#[path = \"../../stdarch/crates/core_arch/src/mod.rs\"]\nmod core_arch;\n");
    write(&dir, "library/core/src/arch.rs", "pub use crate::core_arch::arch::*;\n");
    write(&dir, "library/stdarch/crates/core_arch/src/mod.rs", "pub mod arch {\n    pub use crate::core_arch::simd::*;\n}\npub mod simd;\n");
    write(&dir, "library/stdarch/crates/core_arch/src/simd.rs", "pub fn simd_add() {}\n");
    pkgview::cargo::set_rust_src(Some(Some((dir.join("library"), "0.0.0-test".into()))));
    let r = init_repo();
    write(&r.root, "Cargo.toml", "[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2021\"\n");
    write(&r.root, "Cargo.lock", "version = 4\n\n[[package]]\nname = \"app\"\nversion = \"0.1.0\"\n");
    write(&r.root, "src/main.rs", "fn main() {\n    core::arch::simd_add();\n}\n");
    commit_all(&r.root, "init");
    let store = tempfile::tempdir().unwrap();
    let (_e, cold) = answers(store.path(), &r);
    let want = Some("core@0.0.0-test core_arch::simd::simd_add".to_string());
    assert!(cold.iter().any(|(n, _, _, p)| n == "simd_add" && *p == want), "{cold:?}");
    let (h, m) = counts("cargo");
    assert!(m >= 2, "core and the detached module were parsed");
    pkgview::forget_loaded();
    let (_e2, warm) = answers(store.path(), &r);
    assert_eq!(counts("cargo").1, m, "nothing parsed again");
    assert!(counts("cargo").0 >= h + 2, "core and its detached module came from the store");
    assert_eq!(warm, cold);
}
