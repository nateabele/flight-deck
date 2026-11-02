//! The persistent copy of a built crate view (`pkgstore`, kind `cargo`).
//!
//! What is stored is the view after linking: the module tree, each module's `pub` items and
//! re-exports, the members of types and the detached modules, with symbols shared as they are in
//! memory. Loading it skips every tree-sitter parse, every `strip_fn_bodies` and the link
//! fixpoint, which is where the time went (std, core and alloc alone took about half a CPU
//! second each).
//!
//! An entry is valid for the files the build read: their paths, sizes and modification times
//! are at its head and are checked by `stat` before the rest is decoded. The key names the crate
//! (`name@version`), its root file and, for a detached module, where it was detached; the
//! fingerprint is the set of dependency names the crate was built with, since a path that starts
//! with one is kept as a lazy re-export instead of being looked up.

use super::*;
use crate::pkgstore::{self, Dec, Enc};

pub(super) fn build(root: &Path, id: PackageId, deps: Deps, detached: Option<&Detached>) -> Option<CrateView> {
    let key = format!("{}@{}|{}|{}", id.name, id.version, root.display(), detached.map(|d| format!("{}={}", d.prefix, d.name)).unwrap_or_default());
    let mut names: Vec<&str> = deps.names.iter().map(String::as_str).collect();
    names.sort_unstable();
    let fingerprint = pkgstore::digest(names);
    // Whichever of decode and build runs takes the dependencies; the build leaves the files it
    // read for the encoder.
    let deps = std::cell::RefCell::new(Some(deps));
    let read = std::cell::RefCell::new(Vec::new());
    let package = Arc::new(id.clone());
    let view = pkgstore::cached(
        "cargo",
        &key,
        &fingerprint,
        |raw| decode(raw, &package, &deps),
        || {
            let (view, files) = parse_crate(root, id.clone(), deps.borrow_mut().take()?, detached)?;
            *read.borrow_mut() = files;
            Some(view)
        },
        |view| encode(view, &read.borrow()),
    )?;
    pkgstore::charge("cargo", view.heap_estimate());
    Some(view)
}

fn encode(v: &CrateView, read: &[PathBuf]) -> Option<Vec<u8>> {
    let mut e = Enc::new(&v.package);
    e.u(read.len() as u64);
    for p in read {
        let (size, mtime) = pkgstore::stat_sig(p)?;
        e.s(&p.to_string_lossy());
        e.u(size);
        e.u(u64::try_from(mtime).ok()?);
    }
    e.u(v.files as u64);
    e.u(v.modules.len() as u64);
    for m in &v.modules {
        e.s(&m.path);
        e.u(m.parent.map_or(0, |p| p as u64 + 1));
        enc_items(&mut e, &m.items);
        let mut mods: Vec<_> = m.mods.iter().collect();
        mods.sort();
        e.u(mods.len() as u64);
        for (n, i) in mods {
            e.s(n);
            e.u(*i as u64);
        }
        let mut lazy: Vec<_> = m.lazy.iter().collect();
        lazy.sort_by(|a, b| a.0.cmp(b.0));
        e.u(lazy.len() as u64);
        for (n, l) in lazy {
            e.s(n);
            enc_lazy(&mut e, l);
        }
        e.u(m.globs.len() as u64);
        for g in &m.globs {
            e.u(*g as u64);
        }
        e.u(m.lazy_globs.len() as u64);
        for l in &m.lazy_globs {
            enc_lazy(&mut e, l);
        }
    }
    let mut members: Vec<_> = v.members.iter().collect();
    members.sort_by(|a, b| a.0.cmp(b.0));
    e.u(members.len() as u64);
    for (ty, entries) in members {
        e.s(ty);
        e.u(entries.len() as u64);
        for (home, map) in entries {
            e.u(*home as u64);
            let mut syms: Vec<_> = map.iter().collect();
            syms.sort_by(|a, b| a.0.cmp(b.0));
            e.u(syms.len() as u64);
            for (n, s) in syms {
                e.s(n);
                e.sym(s);
            }
        }
    }
    let mut homes: Vec<_> = v.type_homes.iter().collect();
    homes.sort_by(|a, b| a.0.cmp(b.0));
    e.u(homes.len() as u64);
    for (ty, mods) in homes {
        e.s(ty);
        e.u(mods.len() as u64);
        for m in mods {
            e.u(*m as u64);
        }
    }
    // The detached pseudo-crates, in the order `Deps::detach` registered them.
    let detached: Vec<&Detached> = v.deps.names.iter().filter_map(|n| v.deps.detached.get(n)).collect();
    e.u(detached.len() as u64);
    for d in detached {
        e.s(&d.root.to_string_lossy());
        e.s(&d.prefix);
        e.s(&d.name);
    }
    e.finish()
}

fn enc_items(e: &mut Enc, items: &HashMap<String, Vec<Arc<PkgSymbol>>>) {
    let mut rows: Vec<_> = items.iter().collect();
    rows.sort_by(|a, b| a.0.cmp(b.0));
    e.u(rows.len() as u64);
    for (name, syms) in rows {
        e.s(name);
        e.u(syms.len() as u64);
        for s in syms {
            e.sym(s);
        }
    }
}

fn enc_lazy(e: &mut Enc, l: &Lazy) {
    e.s(&l.krate);
    e.u(l.path.len() as u64);
    for p in &l.path {
        e.s(p);
    }
}

/// The view in `raw`, or `None` when a file it was built from changed or the payload is damaged;
/// `deps` is taken only once the payload is known good, so a failed decode leaves it to the build.
fn decode(raw: &[u8], package: &Arc<PackageId>, deps: &std::cell::RefCell<Option<Deps>>) -> Option<CrateView> {
    let mut d = Dec::new(raw, package.clone())?;
    for _ in 0..d.count()? {
        let path = PathBuf::from(d.str()?);
        let (size, mtime) = (d.u()?, d.u()?);
        // The files the entry was built from must be as it saw them.
        if pkgstore::stat_sig(&path).is_none_or(|(s, m)| s != size || u64::try_from(m).ok() != Some(mtime)) {
            return None;
        }
    }
    let files = d.u()? as usize;
    let n = d.count()?;
    let mut modules = Vec::with_capacity(n);
    for _ in 0..n {
        let path = d.arc()?;
        let parent = d.u()?.checked_sub(1).map(|p| p as u32);
        let items = dec_items(&mut d)?;
        let mods = (0..d.count()?).map(|_| Some((d.string()?, d.u()? as u32))).collect::<Option<HashMap<_, _>>>()?;
        let lazy = (0..d.count()?).map(|_| Some((d.string()?, dec_lazy(&mut d)?))).collect::<Option<HashMap<_, _>>>()?;
        let globs = (0..d.count()?).map(|_| Some(d.u()? as u32)).collect::<Option<Vec<_>>>()?;
        let lazy_globs = (0..d.count()?).map(|_| dec_lazy(&mut d)).collect::<Option<Vec<_>>>()?;
        modules.push(Module { path, parent, items, mods, lazy, globs, lazy_globs, scope: None });
    }
    let mut members: Members = HashMap::new();
    for _ in 0..d.count()? {
        let ty = d.string()?;
        let mut entries = Vec::new();
        for _ in 0..d.count()? {
            let home = d.u()? as u32;
            let map = (0..d.count()?).map(|_| Some((d.string()?, d.sym()?))).collect::<Option<HashMap<_, _>>>()?;
            entries.push((home, map));
        }
        members.insert(ty, entries);
    }
    let mut type_homes: HashMap<String, Vec<u32>> = HashMap::new();
    for _ in 0..d.count()? {
        let ty = d.string()?;
        let mods = (0..d.count()?).map(|_| Some(d.u()? as u32)).collect::<Option<Vec<_>>>()?;
        type_homes.insert(ty, mods);
    }
    let detached = (0..d.count()?).map(|_| Some((PathBuf::from(d.str()?), d.string()?, d.string()?))).collect::<Option<Vec<_>>>()?;
    if !d.end() || modules.iter().any(|m| m.parent.is_some_and(|p| p as usize >= modules.len())) {
        return None;
    }
    let mut deps = deps.borrow_mut().take()?;
    for (root, prefix, name) in detached {
        deps.detach(package, root, &prefix, &name);
    }
    let by_path = modules.iter().enumerate().map(|(i, m)| (m.path.clone(), i as u32)).collect();
    Some(CrateView { package: package.clone(), modules, by_path, members, type_homes, deps, files })
}

fn dec_items(d: &mut Dec) -> Option<HashMap<String, Vec<Arc<PkgSymbol>>>> {
    let mut items = HashMap::new();
    for _ in 0..d.count()? {
        let name = d.string()?;
        let syms = (0..d.count()?).map(|_| d.sym()).collect::<Option<Vec<_>>>()?;
        items.insert(name, syms);
    }
    Some(items)
}

fn dec_lazy(d: &mut Dec) -> Option<Lazy> {
    let krate = d.arc()?;
    let path = (0..d.count()?).map(|_| d.string()).collect::<Option<Vec<_>>>()?;
    Some(Lazy { krate, path })
}

impl CrateView {
    /// Heap bytes this view holds, estimated from struct sizes and string lengths: what the
    /// daemon reports for package views and charges against its memory budget.
    pub(super) fn heap_estimate(&self) -> usize {
        use crate::pkgstore::heap_str;
        use std::mem::size_of;
        let mut seen: std::collections::HashSet<*const PkgSymbol> = std::collections::HashSet::new();
        let mut sym = |s: &Arc<PkgSymbol>| {
            if seen.insert(Arc::as_ptr(s)) {
                // ArcInner (two counts) + the struct + its strings (the module path is shared).
                size_of::<PkgSymbol>() + 16 + heap_str(s.name.len()) + s.signature.as_ref().map_or(0, |g| heap_str(g.len()))
            } else {
                0
            }
        };
        // A hash table entry costs its (key, value) and about a byte of control plus slack.
        const SLOT: usize = 8;
        let mut bytes = 0;
        for m in &self.modules {
            bytes += size_of::<Module>() + heap_str(m.path.len());
            for (k, v) in &m.items {
                bytes += size_of::<(String, Vec<Arc<PkgSymbol>>)>() + SLOT + heap_str(k.len()) + v.capacity() * size_of::<usize>() + v.iter().map(&mut sym).sum::<usize>();
            }
            for k in m.mods.keys() {
                bytes += size_of::<(String, u32)>() + SLOT + heap_str(k.len());
            }
            for (k, l) in &m.lazy {
                bytes += size_of::<(String, Lazy)>() + SLOT + heap_str(k.len()) + l.path.iter().map(|p| size_of::<String>() + heap_str(p.len())).sum::<usize>();
            }
            bytes += m.globs.len() * 4 + m.lazy_globs.iter().map(|l| size_of::<Lazy>() + l.path.iter().map(|p| size_of::<String>() + heap_str(p.len())).sum::<usize>()).sum::<usize>();
        }
        for (ty, entries) in &self.members {
            bytes += size_of::<(String, Vec<()>)>() + SLOT + heap_str(ty.len());
            for (_, map) in entries {
                bytes += size_of::<(u32, HashMap<String, Arc<PkgSymbol>>)>();
                for (k, s) in map {
                    bytes += size_of::<(String, Arc<PkgSymbol>)>() + SLOT + heap_str(k.len()) + sym(s);
                }
            }
        }
        for (ty, mods) in &self.type_homes {
            bytes += size_of::<(String, Vec<u32>)>() + SLOT + heap_str(ty.len()) + mods.len() * 4;
        }
        bytes + self.by_path.len() * (size_of::<(Arc<str>, u32)>() + SLOT)
    }
}
