//! A first build resolves files in parallel; the graph must be exactly the serial one, down to
//! the order of each file's edges and references (which PageRank and block ids follow).
//! `FD_INDEX_SERIAL_RESOLVE` forces the serial pass. One test in this file: it sets the variable
//! for the process.

mod common;
use common::*;
use flightindex::engine::Engine;
use flightindex::graph::ViewGraph;
use std::sync::Arc;

fn fixture() -> Repo {
    let r = init_repo();
    write(&r.root, "lib/shop/order.ex", "defmodule Shop.Order do\n  alias Shop.{Item, Pricing}\n  import Shop.Helpers, only: [slug: 1]\n  def total(items) do\n    %Item{} = hd(items)\n    Pricing.price(items) + slug(1) + Enum.count(items)\n  end\nend\n");
    write(&r.root, "lib/shop/catalog.ex", "defmodule Shop.Item do\n  defstruct [:sku]\nend\n\ndefmodule Shop.Pricing do\n  def price(items), do: length(items)\nend\n");
    write(&r.root, "lib/helpers.ex", "defmodule Shop.Helpers do\n  def slug(s), do: s\nend\n");
    write(&r.root, "elm.json", r#"{"type":"application","source-directories":["src"]}"#);
    write(&r.root, "src/Node.elm", "module Node exposing (Node(..), show)\n\ntype Node\n    = Leaf Int\n\nshow : Node -> String\nshow n =\n    case n of\n        Leaf i ->\n            String.fromInt i\n");
    write(&r.root, "src/Main.elm", "module Main exposing (main)\n\nimport Node exposing (Node(..))\n\nmain =\n    Node.show (Leaf 1)\n");
    write(&r.root, "Cargo.toml", "[package]\nname = \"demo\"\nversion = \"0.1.0\"\nedition = \"2021\"\n");
    write(&r.root, "src/lib.rs", "pub mod a;\npub mod b;\n");
    write(&r.root, "src/a.rs", "use std::collections::HashMap;\nuse crate::b::helper;\n\npub fn make() -> HashMap<u8, u8> {\n    helper();\n    HashMap::new()\n}\n");
    write(&r.root, "src/b.rs", "pub fn helper() {}\n");
    write(&r.root, "py/util.py", "def f():\n    return 1\n");
    write(&r.root, "py/app.py", "from py.util import f\n\ndef g():\n    return f()\n");
    write(&r.root, "web/a.ts", "import { b } from './b';\nexport const a = () => b();\n");
    write(&r.root, "web/b.ts", "export function b() { return 1; }\n");
    for i in 0..40 {
        write(&r.root, &format!("web/gen{i}.ts"), &format!("import {{ b }} from './b';\nimport {{ a }} from './a';\nexport const g{i} = () => a() + b();\n"));
    }
    commit_all(&r.root, "init");
    r
}

/// Everything order-sensitive: each file's resolution as stored, and the ranks.
fn dump(g: &ViewGraph) -> Vec<String> {
    let mut out = g.fingerprint();
    for i in 0..g.files_len() as u32 {
        out.push(format!("{} {:?}", g.file(i).path, g.resolution(i)));
    }
    out.push(format!("{:?}", g.personalized_file_rank(&[], 0.0)));
    out
}

fn build(r: &Repo) -> Vec<String> {
    let dir = tempfile::tempdir().unwrap();
    let e = Engine::open(dir.path().join("store")).unwrap();
    let v = e.view_for_path(&r.root).unwrap();
    e.build(&v, &[], |_| {}).unwrap();
    let g: Arc<ViewGraph> = e.graph(&v).unwrap();
    dump(&g)
}

#[test]
fn parallel_first_build_equals_serial() {
    let r = fixture();
    // SAFETY: the only test of this binary, so no other thread reads the environment.
    unsafe { std::env::set_var("FD_INDEX_SERIAL_RESOLVE", "1") };
    let serial = build(&r);
    unsafe { std::env::remove_var("FD_INDEX_SERIAL_RESOLVE") };
    assert!(serial.len() > 100, "a trivial graph proves nothing");
    for _ in 0..5 {
        assert_eq!(build(&r), serial);
    }
}
