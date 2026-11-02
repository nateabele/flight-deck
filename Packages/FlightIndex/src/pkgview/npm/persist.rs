//! The persistent copy of a parsed declaration file (`pkgstore`, kind `npm`).
//!
//! The parse of a `.d.ts` into scopes depends on nothing but its text and the module name its
//! symbols are reported under, so the key is a digest of exactly those: the same file under any
//! path, package version or repository is one entry, and no fingerprint is needed.

use super::*;
use crate::pkgstore::{self, Dec, Enc};

/// `parse_dts(src, module)`, from the cache when the same text was parsed before.
pub(super) fn scopes(src: &str, module: Arc<str>, package: &Arc<PackageId>) -> Vec<Scope> {
    let key = pkgstore::digest([src.as_bytes(), module.as_bytes()]);
    pkgstore::cached(
        "npm",
        &key,
        "",
        |raw| decode(raw, package),
        || Some(parse_dts(src, module.clone())),
        |scopes| encode(scopes, package),
    )
    .unwrap_or_default()
}

fn encode(scopes: &[Scope], package: &PackageId) -> Option<Vec<u8>> {
    let mut e = Enc::new(package);
    e.u(scopes.len() as u64);
    for sc in scopes {
        enc_decls(&mut e, &sc.values);
        enc_decls(&mut e, &sc.types);
        enc_map(&mut e, &sc.namespaces, |e, v| {
            e.u(v.len() as u64);
            v.iter().for_each(|i| e.u(*i as u64));
        });
        enc_map(&mut e, &sc.members, |e, v| {
            e.u(v.len() as u64);
            for (a, b) in v {
                e.s(a);
                e.s(b);
            }
        });
        enc_map(&mut e, &sc.extends, |e, v| enc_strs(e, v));
        enc_map(&mut e, &sc.imports, |e, (a, b)| {
            e.s(a);
            e.s(b);
        });
        e.u(sc.exports.len() as u64);
        for (a, b) in &sc.exports {
            e.s(a);
            e.s(b);
        }
        e.u(sc.from.len() as u64);
        for (a, b, c) in &sc.from {
            e.s(a);
            e.s(b);
            e.s(c);
        }
        enc_strs(&mut e, &sc.stars);
        e.opt_s(sc.export_eq.as_deref());
        e.opt_s(sc.default.as_deref());
        let mut exported: Vec<&String> = sc.exported.iter().collect();
        exported.sort();
        e.u(exported.len() as u64);
        exported.iter().for_each(|n| e.s(n));
        e.b(sc.explicit);
        e.b(sc.is_module);
        e.u(sc.parent.map_or(0, |p| p as u64 + 1));
        e.s(&sc.prefix);
        e.s(&sc.module);
        e.u(sc.ambient.len() as u64);
        for (n, i) in &sc.ambient {
            e.s(n);
            e.u(*i as u64);
        }
    }
    e.finish()
}

fn enc_strs(e: &mut Enc, v: &[String]) {
    e.u(v.len() as u64);
    v.iter().for_each(|s| e.s(s));
}

/// A map in key order, so equal scopes encode to equal bytes.
fn enc_map<V>(e: &mut Enc, m: &HashMap<String, V>, mut val: impl FnMut(&mut Enc, &V)) {
    let mut rows: Vec<_> = m.iter().collect();
    rows.sort_by(|a, b| a.0.cmp(b.0));
    e.u(rows.len() as u64);
    for (k, v) in rows {
        e.s(k);
        val(e, v);
    }
}

fn enc_decls(e: &mut Enc, m: &HashMap<String, Decl>) {
    enc_map(e, m, |e, d| {
        e.u(d.kind.code() as u64);
        e.s(&d.sig);
        e.opt_s(d.ty.as_deref());
    });
}

fn decode(raw: &[u8], package: &Arc<PackageId>) -> Option<Vec<Scope>> {
    let mut d = Dec::new(raw, package.clone())?;
    let n = d.count()?;
    let mut out = Vec::with_capacity(n);
    for _ in 0..n {
        let values = dec_decls(&mut d)?;
        let types = dec_decls(&mut d)?;
        let namespaces = dec_map(&mut d, |d| (0..d.count()?).map(|_| Some(d.u()? as usize)).collect())?;
        let members = dec_map(&mut d, |d| (0..d.count()?).map(|_| Some((d.string()?, d.string()?))).collect())?;
        let extends = dec_map(&mut d, dec_strs)?;
        let imports = dec_map(&mut d, |d| Some((d.string()?, d.string()?)))?;
        let exports = (0..d.count()?).map(|_| Some((d.string()?, d.string()?))).collect::<Option<Vec<_>>>()?;
        let from = (0..d.count()?).map(|_| Some((d.string()?, d.string()?, d.string()?))).collect::<Option<Vec<_>>>()?;
        let stars = dec_strs(&mut d)?;
        let export_eq = d.opt_s()?;
        let default = d.opt_s()?;
        let exported = (0..d.count()?).map(|_| d.string()).collect::<Option<HashSet<_>>>()?;
        let explicit = d.b()?;
        let is_module = d.b()?;
        let parent = d.u()?.checked_sub(1).map(|p| p as usize);
        let prefix = d.string()?;
        let module = d.arc()?;
        let ambient = (0..d.count()?).map(|_| Some((d.string()?, d.u()? as usize))).collect::<Option<Vec<_>>>()?;
        out.push(Scope { values, types, namespaces, members, extends, imports, exports, from, stars, export_eq, default, exported, explicit, is_module, parent, prefix, module, ambient });
    }
    // Scope indices point into this list; an entry that points outside it is not ours.
    let ok = out.iter().all(|s| s.parent.is_none_or(|p| p < out.len()) && s.namespaces.values().flatten().all(|i| *i < out.len()) && s.ambient.iter().all(|(_, i)| *i < out.len()));
    (d.end() && !out.is_empty() && ok).then_some(out)
}

fn dec_strs(d: &mut Dec) -> Option<Vec<String>> {
    (0..d.count()?).map(|_| d.string()).collect()
}

fn dec_map<V>(d: &mut Dec, mut val: impl FnMut(&mut Dec) -> Option<V>) -> Option<HashMap<String, V>> {
    let n = d.count()?;
    let mut m = HashMap::with_capacity(n);
    for _ in 0..n {
        let k = d.string()?;
        m.insert(k, val(d)?);
    }
    Some(m)
}

fn dec_decls(d: &mut Dec) -> Option<HashMap<String, Decl>> {
    dec_map(d, |d| Some(Decl { kind: PkgKind::from_code(d.u()? as u8)?, sig: d.string()?, ty: d.opt_s()? }))
}

/// Heap bytes the parsed scopes hold, from string lengths and table slots.
pub(super) fn heap_estimate(scopes: &[Scope]) -> usize {
    use crate::pkgstore::heap_str;
    use std::mem::size_of;
    const SLOT: usize = 8;
    let s = |x: &str| heap_str(x.len()) + size_of::<String>();
    let decls = |m: &HashMap<String, Decl>| m.iter().map(|(k, d)| s(k) + SLOT + size_of::<Decl>() + heap_str(d.sig.len()) + d.ty.as_ref().map_or(0, |t| heap_str(t.len()))).sum::<usize>();
    scopes
        .iter()
        .map(|sc| {
            size_of::<Scope>()
                + decls(&sc.values)
                + decls(&sc.types)
                + sc.namespaces.iter().map(|(k, v)| s(k) + SLOT + size_of::<Vec<usize>>() + v.len() * 8).sum::<usize>()
                + sc.members.iter().map(|(k, v)| s(k) + SLOT + size_of::<Vec<()>>() + v.iter().map(|(a, b)| s(a) + s(b)).sum::<usize>()).sum::<usize>()
                + sc.extends.iter().map(|(k, v)| s(k) + SLOT + size_of::<Vec<()>>() + v.iter().map(|x| s(x)).sum::<usize>()).sum::<usize>()
                + sc.imports.iter().map(|(k, (a, b))| s(k) + SLOT + s(a) + s(b)).sum::<usize>()
                + sc.exports.iter().map(|(a, b)| s(a) + s(b)).sum::<usize>()
                + sc.from.iter().map(|(a, b, c)| s(a) + s(b) + s(c)).sum::<usize>()
                + sc.stars.iter().map(|x| s(x)).sum::<usize>()
                + sc.exported.iter().map(|x| s(x) + SLOT).sum::<usize>()
                + s(&sc.prefix)
                + sc.ambient.iter().map(|(a, _)| s(a) + 8).sum::<usize>()
        })
        .sum()
}

/// Heap of a symbol made on demand, with the memo slot (scope, name, namespace) that holds it.
pub(super) fn symbol_heap(x: &PkgSymbol, key_name: usize) -> usize {
    use crate::pkgstore::heap_str;
    use std::mem::size_of;
    size_of::<PkgSymbol>() + 16 + heap_str(x.name.len()) + x.signature.as_ref().map_or(0, |g| heap_str(g.len())) + size_of::<((usize, String, u8), Arc<PkgSymbol>)>() + 8 + heap_str(key_name)
}

/// Heap of a module's export table built on demand: a slot and key per name (the symbols
/// themselves are charged when made).
pub(super) fn table_heap(t: &ModuleExports) -> usize {
    use crate::pkgstore::heap_str;
    use std::mem::size_of;
    let slots = |m: &HashMap<String, Arc<PkgSymbol>>| m.keys().map(|k| size_of::<(String, Arc<PkgSymbol>)>() + 8 + heap_str(k.len())).sum::<usize>();
    size_of::<ModuleExports>() + 16 + slots(&t.values) + slots(&t.types) + t.members.keys().map(|k| size_of::<(String, Arc<ModuleExports>)>() + 8 + heap_str(k.len())).sum::<usize>()
}

#[cfg(test)]
mod tests {
    use super::*;

    const DTS: &str = r#"import { Matchers } from './chunks/matchers.js';
import * as ns from "other";
import Z = ns.Q;
export { describe, it as test } from '@tester/runner';
export * from './more';
export * as everything from './all';
interface Base { id(): string; }
interface Utils extends Base { fn(): void; useFakeTimers(): void; }
declare const vi: Utils;
declare class Widget extends Base { size: number; draw(): void; }
declare function make(name: string): Widget;
declare enum Level { Low, High }
type Alias = Record<string, number>;
declare namespace Chai { interface Assertion { ok: boolean; } function assert(x: unknown): void; }
declare module "ambient" { function inside(): void; }
export { vi, make as build };
export default Widget;
"#;

    #[test]
    fn a_parsed_file_survives_the_store_unchanged() {
        let pkg = Arc::new(PackageId { manager: "npm", name: "tester".into(), version: "1.0.0".into() });
        let scopes = parse_dts(DTS, Arc::from("tester"));
        assert!(scopes.len() >= 2, "the file and a namespace are scopes");
        let raw = encode(&scopes, &pkg).unwrap();
        let back = decode(&raw, &pkg).expect("decodes");
        assert_eq!(encode(&back, &pkg).unwrap(), raw, "re-encoding the decoded scopes gives the same bytes");
        for (a, b) in scopes.iter().zip(&back) {
            let mut x: Vec<_> = a.values.iter().map(|(k, d)| (k.clone(), d.kind.code(), d.sig.clone(), d.ty.clone())).collect();
            let mut y: Vec<_> = b.values.iter().map(|(k, d)| (k.clone(), d.kind.code(), d.sig.clone(), d.ty.clone())).collect();
            x.sort();
            y.sort();
            assert_eq!(x, y);
            assert_eq!((&a.exports, &a.from, &a.stars, &a.export_eq, &a.default, a.explicit, a.is_module, a.parent, &a.prefix, &a.module, &a.ambient), (&b.exports, &b.from, &b.stars, &b.export_eq, &b.default, b.explicit, b.is_module, b.parent, &b.prefix, &b.module, &b.ambient));
            assert_eq!((a.types.len(), a.namespaces.len(), a.members.len(), a.extends.len(), a.imports.len(), a.exported.len()), (b.types.len(), b.namespaces.len(), b.members.len(), b.extends.len(), b.imports.len(), b.exported.len()));
        }
        assert!(back[0].values.contains_key("vi") && back[0].namespaces.contains_key("Chai") && back[0].extends.contains_key("Utils"));
        // The payload is damaged or short: not a scope list.
        assert!(decode(&raw[..raw.len() / 2], &pkg).is_none());
        assert!(decode(&[], &pkg).is_none());
    }

    #[test]
    fn ambient_modules_of_a_global_script_survive_too() {
        let pkg = Arc::new(PackageId { manager: "npm", name: "@types/node".into(), version: "20.0.0".into() });
        let scopes = parse_dts("declare module \"path\" {\n    namespace path { interface P { join(...p: string[]): string; } }\n    const path: path.P;\n    export = path;\n}\ndeclare module \"node:path\" {\n    import path = require(\"path\");\n    export = path;\n}\n", Arc::from("node"));
        assert_eq!(scopes[0].ambient.len(), 2);
        let raw = encode(&scopes, &pkg).unwrap();
        let back = decode(&raw, &pkg).unwrap();
        assert_eq!(back[0].ambient, scopes[0].ambient);
        assert_eq!(back.iter().map(|s| s.export_eq.clone()).collect::<Vec<_>>(), scopes.iter().map(|s| s.export_eq.clone()).collect::<Vec<_>>());
        assert_eq!(encode(&back, &pkg).unwrap(), raw);
    }

    #[test]
    fn a_file_is_one_entry_wherever_it_is_read_from() {
        // The key is the text and the module name, nothing about the package or path.
        assert_eq!(pkgstore::digest([DTS.as_bytes(), b"tester"]), pkgstore::digest([DTS.as_bytes(), b"tester"]));
        assert_ne!(pkgstore::digest([DTS.as_bytes(), b"tester"]), pkgstore::digest([DTS.as_bytes(), b"tester/sub"]));
        assert_ne!(pkgstore::digest([b"ab".as_slice(), b"c"]), pkgstore::digest([b"a".as_slice(), b"bc"]));
    }
}
