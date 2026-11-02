//! The persistent copy of an SDK module's surface (`pkgstore`, kind `swift`). The fingerprint is
//! the path, size and modification time of the module's textual interface and of every file of
//! its framework headers (and API notes) it was read from; the key names the SDK and the module.

use super::*;
use crate::pkgstore::{self, Dec, Enc};

/// The surface of `name` in `sdk`, from the cache when the interface and headers are as they
/// were. `sources` are the files and directories `build` reads.
pub(super) fn module(sdk: &Sdk, name: &str, pkg: &Arc<PackageId>, sources: &[&Path], build: impl FnOnce() -> Option<SwiftModule>) -> Option<SwiftModule> {
    let Some(fingerprint) = pkgstore::tree_fingerprint(sources) else { return build() };
    let key = format!("{}@{}|{}|{name}", sdk.name, sdk.version, sdk.root.display());
    pkgstore::cached("swift", &key, &fingerprint, |raw| decode(raw, name, pkg), build, encode)
}

fn encode(m: &SwiftModule) -> Option<Vec<u8>> {
    let mut e = Enc::new(&m.package);
    enc_syms(&mut e, &m.top);
    let mut types: Vec<_> = m.types.iter().collect();
    types.sort_by(|a, b| a.0.cmp(b.0));
    e.u(types.len() as u64);
    for (ty, info) in types {
        e.s(ty);
        e.u(info.supers.len() as u64);
        info.supers.iter().for_each(|s| e.s(s));
        e.b(info.declared);
        let mut members: Vec<_> = info.members.iter().collect();
        members.sort_by(|a, b| a.0.cmp(b.0));
        e.u(members.len() as u64);
        for (n, mem) in members {
            e.s(n);
            e.sym(&mem.sym);
            e.opt_s(mem.ty.as_deref());
        }
    }
    let mut objc: Vec<_> = m.objc_names.iter().collect();
    objc.sort();
    e.u(objc.len() as u64);
    for (a, b) in objc {
        e.s(a);
        e.s(b);
    }
    e.u(m.reexports.len() as u64);
    m.reexports.iter().for_each(|r| e.s(r));
    e.finish()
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

fn decode(raw: &[u8], name: &str, pkg: &Arc<PackageId>) -> Option<SwiftModule> {
    let mut d = Dec::new(raw, pkg.clone())?;
    let mut m = SwiftModule::new(name, pkg.clone());
    for _ in 0..d.count()? {
        let n = d.string()?;
        m.top.insert(n, d.sym()?);
    }
    for _ in 0..d.count()? {
        let ty = d.string()?;
        let supers = (0..d.count()?).map(|_| d.string()).collect::<Option<Vec<_>>>()?;
        let declared = d.b()?;
        let mut members = HashMap::new();
        for _ in 0..d.count()? {
            let n = d.string()?;
            members.insert(n, Member { sym: d.sym()?, ty: d.opt_s()? });
        }
        m.types.insert(ty, TypeInfo { members, supers, declared });
    }
    for _ in 0..d.count()? {
        let a = d.string()?;
        m.objc_names.insert(a, d.string()?);
    }
    m.reexports = (0..d.count()?).map(|_| d.string()).collect::<Option<Vec<_>>>()?;
    d.end().then_some(m)
}

/// Heap bytes of a module: a slot and key per name, each distinct symbol once.
pub(super) fn heap_estimate(m: &SwiftModule) -> usize {
    use crate::pkgstore::heap_str;
    use std::mem::size_of;
    const SLOT: usize = 8;
    let sym = |s: &PkgSymbol| size_of::<PkgSymbol>() + 16 + heap_str(s.name.len()) + heap_str(s.module.len()) + s.signature.as_ref().map_or(0, |g| heap_str(g.len()));
    let mut bytes = size_of::<SwiftModule>();
    for (k, s) in &m.top {
        bytes += size_of::<(String, Arc<PkgSymbol>)>() + SLOT + heap_str(k.len()) + sym(s);
    }
    for (ty, info) in &m.types {
        bytes += size_of::<(String, TypeInfo)>() + SLOT + heap_str(ty.len()) + info.supers.iter().map(|s| size_of::<String>() + heap_str(s.len())).sum::<usize>();
        for (n, mem) in &info.members {
            bytes += size_of::<(String, Member)>() + SLOT + heap_str(n.len()) + sym(&mem.sym) + mem.ty.as_ref().map_or(0, |t| heap_str(t.len()));
        }
    }
    bytes + m.objc_names.iter().map(|(a, b)| size_of::<(String, String)>() + SLOT + heap_str(a.len()) + heap_str(b.len())).sum::<usize>()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_module_survives_the_store_unchanged() {
        let pkg = Arc::new(PackageId { manager: "swift-sdk", name: "macosx".into(), version: "1.0".into() });
        let mut m = SwiftModule::new("Foundation", pkg.clone());
        interface::parse(
            &mut m,
            "@_exported import Observation\n@frozen public struct UUID : Swift.Hashable, Swift.Sendable {\n  public var uuidString: Swift.String { get }\n  public init()\n}\n\
             extension Foundation.FileManager {\n  public func url(for directory: Foundation.FileManager.SearchPathDirectory) throws -> Foundation.URL\n}\n\
             public func NSLog(_ format: Swift.String)\n",
        );
        m.objc_names.insert("NSFileManager".into(), "FileManager".into());
        let raw = encode(&m).unwrap();
        let back = decode(&raw, "Foundation", &pkg).expect("decodes");
        assert_eq!(encode(&back).unwrap(), raw);
        assert_eq!(back.reexports, m.reexports);
        assert_eq!(back.objc_names, m.objc_names);
        assert_eq!(back.names(), m.names());
        assert_eq!(back.types["UUID"].supers, ["Hashable", "Sendable"]);
        assert_eq!(back.types["UUID"].members["uuidString"].ty.as_deref(), Some("String"));
        assert_eq!(&*back.types["FileManager"].members["url"].sym.module, "Foundation.FileManager");
        assert_eq!(back.types["FileManager"].declared, m.types["FileManager"].declared);
        assert!(back.top.contains_key("NSLog") && back.top.contains_key("UUID"));
        assert!(decode(&raw[..raw.len() - 3], "Foundation", &pkg).is_none());
        assert!(heap_estimate(&back) > 0);
    }
}
