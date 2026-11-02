//! The persistent copy of an Elixir application's package view (`pkgstore`, kind `hex`): its
//! modules and what each `use` of them imports. The fingerprint is the path, size and
//! modification time of every file the view was read from (an application's `ebin/` for the
//! standard library; a dependency's `lib/` and, when one is read, its compiled `ebin/`).

use super::*;
use crate::pkgstore::{self, Dec, Enc};
use crate::pkgview::persist as modules;

/// `build()`'s package, from the cache when `key` was stored for files as they are now.
/// `sources` are the files and directories the view is read from; with none readable the view
/// is built and not cached.
pub(super) fn package(key: &str, sources: &[&Path], id: &Arc<PackageId>, build: impl FnOnce() -> Option<ExPackage>) -> Option<ExPackage> {
    let Some(fingerprint) = pkgstore::tree_fingerprint(sources) else { return build() };
    let p = pkgstore::cached("hex", key, &fingerprint, |raw| decode(raw, id), build, encode)?;
    Some(p)
}

fn encode(p: &ExPackage) -> Option<Vec<u8>> {
    let mut e = Enc::new(&p.id);
    modules::encode_modules(&mut e, &p.modules).then_some(())?;
    let mut using: Vec<_> = p.using.iter().collect();
    using.sort_by(|a, b| a.0.cmp(b.0));
    e.u(using.len() as u64);
    for (m, list) in using {
        e.s(m);
        e.u(list.len() as u64);
        for u in list.iter() {
            e.s(&u.module);
            match &u.only {
                None => e.u(0),
                Some(names) => {
                    e.u(names.len() as u64 + 1);
                    names.iter().for_each(|n| e.s(n));
                }
            }
            e.b(u.is_use);
            e.opt_s(u.alias.as_deref());
        }
    }
    e.finish()
}

fn decode(raw: &[u8], id: &Arc<PackageId>) -> Option<ExPackage> {
    let mut d = Dec::new(raw, id.clone())?;
    let modules = modules::decode_modules(&mut d)?;
    let mut using = HashMap::new();
    for _ in 0..d.count()? {
        let m = d.string()?;
        let mut list = Vec::new();
        for _ in 0..d.count()? {
            let module = d.string()?;
            let only = match d.u()? {
                0 => None,
                n => Some((1..n).map(|_| d.string()).collect::<Option<Vec<_>>>()?),
            };
            let is_use = d.b()?;
            let alias = d.opt_s()?;
            list.push(UsingImport { module, only, is_use, alias });
        }
        using.insert(m, Arc::<[UsingImport]>::from(list));
    }
    d.end().then(|| ExPackage { id: id.clone(), modules, using })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hexview::beam::DefKind;

    #[test]
    fn an_application_survives_the_store_unchanged() {
        let id = Arc::new(PackageId { manager: "hex", name: "jason".into(), version: "1.4.4".into() });
        let defs = |kind, name: &str, sig: &str| Def { kind, name: name.into(), signature: Some(sig.into()) };
        let mut by_module: HashMap<String, Vec<Def>> = HashMap::new();
        by_module.insert("Jason".into(), vec![defs(DefKind::Function, "encode!", "encode!(term, opts)"), defs(DefKind::Function, "encode!", "encode!(term)"), defs(DefKind::Macro, "sigil_j", "sigil_j(t, m)"), defs(DefKind::Type, "encode_opt", "encode_opt()")]);
        by_module.insert("Jason.Encoder".into(), vec![defs(DefKind::Function, "encode", "encode(value, opts)")]);
        let using: HashMap<String, Arc<[UsingImport]>> = [(
            "Jason.Encoder".to_string(),
            Arc::<[UsingImport]>::from(vec![
                UsingImport { module: "Kernel".into(), only: Some(vec!["def".into(), "defp".into()]), is_use: false, alias: None },
                UsingImport { module: "Jason.Helpers".into(), only: None, is_use: true, alias: None },
                UsingImport { module: "Jason.Codegen".into(), only: Some(vec![]), is_use: false, alias: Some("CG".into()) },
            ]),
        )]
        .into();
        let p = ExPackage { modules: build_modules(&id, by_module), id: id.clone(), using };
        let raw = encode(&p).unwrap();
        let back = decode(&raw, &id).expect("decodes");
        assert_eq!(encode(&back).unwrap(), raw);
        assert_eq!(back.using["Jason.Encoder"].as_ref(), p.using["Jason.Encoder"].as_ref(), "`only: []` stays distinct from no `only`");
        let (a, b) = (&p.modules["Jason"], &back.modules["Jason"]);
        assert_eq!(a.values.keys().collect::<std::collections::BTreeSet<_>>(), b.values.keys().collect::<std::collections::BTreeSet<_>>());
        assert_eq!(a.values["encode!"].signature, b.values["encode!"].signature);
        assert_eq!(b.values["sigil_j"].kind, crate::pkgview::PkgKind::Macro);
        assert_eq!(b.types["Jason"].kind, crate::pkgview::PkgKind::Module);
        assert!(decode(&raw[..raw.len() - 2], &id).is_none());
    }
}
