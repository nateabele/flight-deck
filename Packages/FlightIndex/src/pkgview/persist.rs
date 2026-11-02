//! `PkgModules` (Elm packages, Elixir applications) as `pkgstore` payloads, and the estimate of
//! their heap that `status` reports.

use super::{ModuleExports, PkgModules, PkgSymbol};
use crate::pkgstore::{heap_str, Dec, Enc};
use std::collections::HashMap;
use std::sync::Arc;

/// Write `modules`. `false` when they cannot be written faithfully (a module with `members`,
/// which only npm fills, or a symbol of another package): the caller then skips the cache.
pub(crate) fn encode_modules(e: &mut Enc, modules: &PkgModules) -> bool {
    let mut rows: Vec<_> = modules.iter().collect();
    rows.sort_by(|a, b| a.0.cmp(b.0));
    e.u(rows.len() as u64);
    for (name, m) in rows {
        if !m.members.is_empty() {
            return false;
        }
        e.s(name);
        e.s(&m.name);
        enc_syms(e, &m.values);
        enc_syms(e, &m.types);
        let mut ctors: Vec<_> = m.ctors_of.iter().collect();
        ctors.sort_by(|a, b| a.0.cmp(b.0));
        e.u(ctors.len() as u64);
        for (t, cs) in ctors {
            e.s(t);
            e.u(cs.len() as u64);
            cs.iter().for_each(|c| e.s(c));
        }
    }
    true
}

fn enc_syms(e: &mut Enc, m: &HashMap<String, Arc<PkgSymbol>>) {
    let mut rows: Vec<_> = m.iter().collect();
    rows.sort_by(|a, b| a.0.cmp(b.0));
    e.u(rows.len() as u64);
    for (n, s) in rows {
        e.s(n);
        e.sym(s);
    }
}

pub(crate) fn decode_modules(d: &mut Dec) -> Option<PkgModules> {
    let n = d.count()?;
    let mut out = PkgModules::with_capacity(n);
    for _ in 0..n {
        let key = d.string()?;
        let name = d.arc()?;
        let values = dec_syms(d)?;
        let types = dec_syms(d)?;
        let mut ctors_of = HashMap::new();
        for _ in 0..d.count()? {
            let t = d.string()?;
            ctors_of.insert(t, (0..d.count()?).map(|_| d.string()).collect::<Option<Vec<_>>>()?);
        }
        out.insert(key, Arc::new(ModuleExports { package: d.package.clone(), name, values, types, ctors_of, members: HashMap::new() }));
    }
    Some(out)
}

fn dec_syms(d: &mut Dec) -> Option<HashMap<String, Arc<PkgSymbol>>> {
    let n = d.count()?;
    let mut m = HashMap::with_capacity(n);
    for _ in 0..n {
        let k = d.string()?;
        m.insert(k, d.sym()?);
    }
    Some(m)
}

/// Heap bytes of `modules`: a table slot and key per name, each distinct symbol once.
pub(crate) fn modules_heap(modules: &PkgModules) -> usize {
    use std::mem::size_of;
    const SLOT: usize = 8;
    let mut seen: std::collections::HashSet<*const PkgSymbol> = std::collections::HashSet::new();
    let mut bytes = 0;
    for (k, m) in modules {
        bytes += size_of::<ModuleExports>() + 16 + heap_str(k.len()) + SLOT;
        for t in [&m.values, &m.types] {
            for (n, s) in t {
                bytes += size_of::<(String, Arc<PkgSymbol>)>() + SLOT + heap_str(n.len());
                if seen.insert(Arc::as_ptr(s)) {
                    bytes += size_of::<PkgSymbol>() + 16 + heap_str(s.name.len()) + s.signature.as_ref().map_or(0, |g| heap_str(g.len()));
                }
            }
        }
        for (t, cs) in &m.ctors_of {
            bytes += size_of::<(String, Vec<String>)>() + SLOT + heap_str(t.len()) + cs.iter().map(|c| size_of::<String>() + heap_str(c.len())).sum::<usize>();
        }
    }
    bytes
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pkgview::{parse_docs, PackageId};

    const DOCS: &str = r#"[{"name":"List","comment":"","unions":[],"aliases":[],"values":[{"name":"map","comment":"","type":"(a -> b) -> List a -> List b"}],"binops":[]},
        {"name":"Maybe","comment":"","unions":[{"name":"Maybe","comment":"","args":["a"],"cases":[["Just",["a"]],["Nothing",[]]]}],
         "aliases":[{"name":"Point","comment":"","args":[],"type":"{ x : Float }"}],"values":[],"binops":[{"name":"|>","comment":"","type":"a -> (a -> b) -> b","associativity":"left","precedence":0}]}]"#;

    #[test]
    fn elm_modules_survive_the_store_unchanged() {
        let id = Arc::new(PackageId { manager: "elm", name: "elm/core".into(), version: "1.0.5".into() });
        let modules = parse_docs(DOCS, &id).unwrap();
        let mut e = Enc::new(&id);
        assert!(encode_modules(&mut e, &modules));
        let raw = e.finish().unwrap();
        let mut d = Dec::new(&raw, id.clone()).unwrap();
        let back = decode_modules(&mut d).unwrap();
        assert!(d.end());
        let mut e2 = Enc::new(&id);
        assert!(encode_modules(&mut e2, &back));
        assert_eq!(e2.finish().unwrap(), raw);
        let maybe = &back["Maybe"];
        assert_eq!(maybe.ctors_of["Maybe"], ["Just", "Nothing"]);
        assert_eq!(maybe.values["Just"].signature.as_deref(), Some("a -> Maybe a"));
        assert!(maybe.values.contains_key("Point") && maybe.types.contains_key("Point"), "a record alias is a constructor too");
        assert!(back["List"].types.contains_key("List"), "the built-in List type");
        assert!(Arc::ptr_eq(&maybe.types["Maybe"].package, &back["List"].values["map"].package), "one package id for the whole payload");
        assert!(modules_heap(&back) > 0);
    }
}
