# Memory footprint of fdindex's in-memory code graphs: academic techniques beyond the earlier report

Scope note: everything already covered in `reports/Code index research leads.md` (lasso interning, CSR, Elias–Fano, Roaring, WebGraph BV, k²-trees, `im` HAMTs, He/Zeng/Suel two-level index, Zoekt, mimalloc/pressure relief) is not repeated. Where a source below adds new measured evidence to one of those, it says so. All fdindex payoffs are estimates (est.) worked out from the brief's baseline: ~2,900 files, ~42k symbols, ~650k reference sites, a ~129 MB first graph, ~50 MB for each extra commit, 42 cached graphs ≈ 1.8–2.4 GB. Nothing here was measured on fdindex.

Ranked summary by payoff/effort (est.):

| Rank | Technique | Source | fdindex payoff (est.) | Effort |
|---|---|---|---|---|
| 1 | Coarse hash-consing of per-file resolved blocks, keyed by (blob, interface hash), shared as `Arc` across graphs | Steindorfer & Vinju ICPE 2016 (sharing model); Glean/early-cutoff ideas from the earlier report | Most of ~50 MB per extra graph turns into pointers to shared blocks. Only changed files and their importers get new blocks | Low–medium |
| 2 | GraphPool-style union graph with *dependent* snapshot bits (2 bits per view, relative to a materialized parent) | Khurana & Deshpande, arXiv 1207.5777 | New evidence for the earlier report's "B2": 100 snapshots 50 GB → ~600 MB measured. The dependent-bit trick makes per-view cost scale with the diff | Medium–high |
| 3 | LLAMA-style multiversioned CSR: chunk the edge/site arrays into fixed pages and share unchanged pages across versions with copy-on-write | Macko et al. ICDE 2015 | A new commit copies only the pages that hold changed files' rows. With file-ordered ids that is a few pages per changed file | Medium |
| 4 | File-major id ordering (sites and edges sorted by file, then symbol), optionally refined with BP/recursive bisection | Dhulipala et al. KDD 2016 (arXiv 1602.08820); Wei et al. SIGMOD 2016 (Gorder) | Makes #3 and Elias–Fano/delta coding effective. BP gives ~50% over natural order, 5–20% over the best alternative | Low for file-major / medium for BP |
| 5 | Front-coded (PFC/HTFC) sorted name dictionary instead of a hash interner for the *frozen* per-repo pool | Martínez-Prieto et al., Information Systems 2016; `fcsd` crate | Names to 5–35% of raw bytes at 1–6 µs locate. Only worth it after interning, and only if the name pool is large | Low (crate exists) |
| 6 | Functional compressed trees (Aspen C-trees / CPAM PaC-trees) for adjacency with O(1) snapshots | Dhulipala et al. PLDI 2019, PLDI 2022 | 2.7–6.8 B/edge with snapshots that share all untouched chunks. No Rust port known | High |
| 7 | Binary fuse filters for negative lookups (e.g. "is this name defined anywhere in the repo?") | Graf & Lemire, ACM JEA 2022 (arXiv 2201.01174) | ~9 bits per key at 0.39% FPR. A speed win, small memory win | Low |
| 8 | Quantized PageRank (u16) | — (arithmetic only) | 42k × f32 = 168 KB per graph, so u16 saves ~84 KB. Negligible: skip | Trivial |

## 1. Compressing many versions of an evolving graph (temporal/versioned storage, memory per snapshot)

### Takeaway
The measured evidence strongly favours "one shared physical structure + cheap per-version metadata" over per-version copies. GraphPool held 100 snapshots in ~600 MB instead of 50 GB. LLAMA and Aspen/CPAM get snapshots by sharing unchanged pages or tree chunks. For fdindex, the cheapest version of this idea is page-level or file-block-level `Arc` sharing (LLAMA-style), because fdindex already builds graphs per commit and cannot easily rewrite resolution to be bitset-aware.

### Cited Findings
- **DeltaGraph / GraphPool** — Udayan Khurana & Amol Deshpande, "Efficient Snapshot Retrieval over Historical Graph Data", arXiv 1207.5777 (2012). The arXiv page names no venue. The ICDE 2013 attribution in the brief could not be confirmed. — [arXiv](https://arxiv.org/pdf/1207.5777), [ar5iv HTML](https://ar5iv.arxiv.org/html/1207.5777)
  - DeltaGraph is a hierarchical index whose leaves are equi-spaced snapshots and whose interior nodes hold deltas from their children. Construction parameters trade retrieval time against storage — [arXiv](https://arxiv.org/pdf/1207.5777)
  - GraphPool keeps one in-memory union graph of all active graphs. Each node, edge and attribute value carries a bitmap of the graphs that contain it, plus a GraphID→bit table — [ar5iv](https://ar5iv.arxiv.org/html/1207.5777)
  - **Dependent snapshots:** each historical snapshot gets two bits. If the first bit is set, membership equals a referenced materialized graph's. Otherwise the second bit gives membership directly. So a snapshot that differs only slightly from a materialized graph does not need a bit set on every element — [ar5iv](https://ar5iv.arxiv.org/html/1207.5777)
  - Measured: on Dataset 2, 100 snapshots stored disjointly would need 50 GB, and GraphPool needs about 600 MB (~83×). Dataset 1 stays nearly constant as snapshots accumulate, because each snapshot is a subset of the current graph — [ar5iv](https://ar5iv.arxiv.org/html/1207.5777)
- **LLAMA** — Peter Macko, Virendra Marathe, Daniel Margo, Margo Seltzer, "LLAMA: Efficient Graph Analytics Using Large Multiversioned Arrays", ICDE 2015, pp. 363–374. — [Harvard DASH](https://dash.harvard.edu/entities/publication/73120379-0589-6bd4-e053-0100007fdf3b), [code](https://github.com/goatdb/llama)
  - Uses a CSR variant built on large multiversioned arrays. Each batch of updates makes a new copy-on-write snapshot, and newer snapshots share unchanged data pages with older ones. Snapshots can be persisted and mmap'd — [search summary of the paper and repo](https://github.com/goatdb/llama)
  - Performs comparably to immutable in-memory systems on graphs that fit in memory — [Harvard DASH](https://dash.harvard.edu/entities/publication/73120379-0589-6bd4-e053-0100007fdf3b)
  - In Aspen's measurements LLAMA uses ~13.1–13.4 bytes/edge (computed from Aspen's tables), 1.9–3.5× Aspen's memory — [Aspen ar5iv](https://ar5iv.labs.arxiv.org/html/1904.08380)
- **Aspen (C-trees)** — Laxman Dhulipala, Guy Blelloch, Julian Shun, "Low-Latency Graph Streaming Using Compressed Purely-Functional Trees", PLDI 2019 (arXiv 1904.08380). — [arXiv](https://arxiv.org/abs/1904.08380)
  - Purely functional trees whose leaves are chunks (expected size 2⁸ elements) of difference-encoded neighbours. Every update produces a new version that copies only the changed root-to-chunk path, so snapshots are lightweight — [ar5iv](https://ar5iv.labs.arxiv.org/html/1904.08380)
  - Bytes per edge, computed from the paper's tables (GB = 10⁹): with difference encoding 6.8 (LiveJournal), 3.8 (Orkut), 3.9 (Twitter), 2.7–3.1 (ClueWeb/Hyperlink); without DE ~6.3–8.7; uncompressed trees ~30–32; Ligra+ (static) 1.3–2.9; Stinger 34–58 — [ar5iv](https://ar5iv.labs.arxiv.org/html/1904.08380)
  - Chunking matters a lot: on Twitter, memory falls from 68.83 GB at b=2¹ to 9.42 GB at b=2⁸, then flattens (9.03 GB at b=2¹⁰). BFS is fastest at b=2⁸ — [ar5iv](https://ar5iv.labs.arxiv.org/html/1904.08380)
  - The paper gives no measured memory figure for holding many versions at once — [ar5iv](https://ar5iv.labs.arxiv.org/html/1904.08380)
- **CPAM / PaC-trees** — Laxman Dhulipala, Guy Blelloch, Yan Gu, Yihan Sun, "PaC-trees: Supporting Parallel and Compressed Purely-Functional Collections", PLDI 2022 (arXiv 2204.06077). — [arXiv](https://arxiv.org/abs/2204.06077)
  - Blocked leaves in functional trees. About a quarter of PAM's space on microbenchmarks, 2.1–7.8× less on applications. For graphs, 1.3–2.6× less space than Aspen with 1.6× faster batch updates — [arXiv](https://arxiv.org/abs/2204.06077)
- **CHAMP** (new evidence on persistent hash maps, adjacent to the `im` item already covered) — Michael Steindorfer & Jurgen Vinju, "Optimizing Hash-Array Mapped Tries for Fast and Lean Immutable JVM Collections", OOPSLA 2015, pp. 783–800. The authors report a smaller memory footprint than Scala's and Clojure's HAMTs, with 1.3–6.7× faster iteration and 3–25.4× faster equality checks. The gain comes from splitting each node's array into data and sub-node sections — [TU/e record](https://research.tue.nl/en/publications/optimizing-hash-array-mapped-tries-for-fast-and-lean-immutable-jv/), [Morning Paper summary](https://blog.acolyer.org/2015/11/27/hamt/)

### Inferences
- **GraphPool is direct, measured support for the earlier report's "B2 union graph + per-view bitset" proposal**, and it adds one refinement: dependent snapshot bits. In fdindex, the natural "materialized graph" is the base commit of a repo (or the most-recently-built graph). Each nearby commit's graph stores two bits per element, and the second bit only needs to be set for elements in changed files. Est. per-view cost: 650k sites × 2 bits ≈ 160 KB uncompressed, or much less as two Roaring bitmaps (one per bit plane). That is against ~50 MB today. Effort stays high, because PageRank and the unique-name fallback must be computed per view over the bitmap-filtered union.
- **LLAMA-style page sharing is the lower-effort route to most of the same win.** Store each graph's big arrays (sites, edges, CSR offsets) as `Vec<Arc<[T; PAGE]>>` with rows ordered file-major (see Q4). When building commit N+1 from N, reuse every page whose content hash is unchanged. Changed files invalidate only the pages that hold their rows. Est.: if a nearby commit touches 1–2% of files, and importer re-resolution touches maybe 5–10% of rows, then ≥85–90% of pages are shared and ~50 MB per extra graph becomes ~5–8 MB. The offsets arrays shift when row counts change, so they should be per-file local offsets (a file-indexed table of page/offset starts) rather than global prefix sums. Otherwise one insertion dirties every later page. Effort: medium, with no change to resolution logic.
- **Aspen/CPAM shows the ceiling, not the plan.** ~3–7 B/edge *with* free snapshots is the best measured combination of compression and versioning. But no Rust port is known (see Gaps), and at fdindex's scale (~650k sites per graph) the constant factors of a hand-rolled functional tree probably eat much of the win. Chunk size is the main lesson: per-element tree nodes cost ~30 B/edge, and chunks of ~256 cut that 3–10×. Any persistent structure fdindex adopts (including `im`) should hold chunks, not individual sites.
- CHAMP's evidence says that if `im`-style maps are used for per-version symbol tables, a CHAMP-layout map is leaner than a classic HAMT. Rust's `rpds`/`im` layouts were not checked against CHAMP.

### Gaps
- No measured "memory per extra snapshot" figure exists for LLAMA or Aspen in the sources read. Their versioning cost is argued structurally, not measured as N-snapshot totals.
- Terrace (SIGMOD 2021), GraphOne (FAST 2019), TeGraph and Sortledton were not read within the tool budget. From the abstracts known, they target update throughput more than multi-version memory, but this is unverified.
- Temporal compact structures (EdgeLog, CET, TGCSA, Caro/Rodríguez/Brisaboa) exist, but no bits-per-contact numbers were retrieved — [TGCSA arXiv 1812.11244](https://arxiv.org/pdf/1812.11244). They suit "edge active during [t1,t2)" logs over linear time. fdindex versions form a commit DAG with worktrees, so the fit is weaker.
- Whether an Aspen/CPAM Rust implementation exists is unknown. None was found.

## 2. Compact representations for labelled graphs and name→sites maps (string dictionaries, wavelet trees, grammar compression, succinct trees)

### Takeaway
For the name pool, Martínez-Prieto et al.'s measured map says bucketed front-coding (PFC/HTFC) over a sorted array dominates the space/time trade-off at 5–35% of raw size with 1–6 µs lookups, and a Rust crate (`fcsd`) implements plain PFC. But after interning, the name pool is likely a small slice of a graph. The bigger lever for name→sites is layout: sort sites by (file, name_id, line) and delta-code them. Wavelet trees, r-index and LOUDS/BP ordinal trees are not justified at this scale.

### Cited Findings
- **Practical compressed string dictionaries** — Miguel A. Martínez-Prieto, Nieves Brisaboa, Rodrigo Cánovas, Francisco Claude, Gonzalo Navarro, *Information Systems* 56 (2016) 73–108, DOI 10.1016/j.is.2015.08.008. — [repositorio.uchile.cl](https://repositorio.uchile.cl/handle/2250/138288?show=full), [PDF](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)
  - Five families (compressed hashing, front-coding, Re-Pair DAC, FM-index, XBW tries), tested on words, URLs, URIs, literals, geographic names and DNA — [PDF](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)
  - "The best techniques, dominating the space/time tradeoff map, turn out to be variants of binary searching that compress the dictionary using combinations of Hu-Tucker, Front-Coding, and/or Re-Pair." — [PDF, §11](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)
  - Measured ranges (as % of raw bytes, one byte per character): XBW 3–20% but 20–200 µs locate and 50–500 µs extract. HTFC 5–35% with 1–6 µs locate and 0.4–2 µs extract. PFC 8–55% with 1–2 µs locate and 0.2–0.4 µs extract. HashDAC-rp 12–65% with 0.5–3.2 µs locate. Plain hashing 60–100% — [PDF, §10](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)
  - Compression depends on shared prefixes. URIs reach ~3–5%, while geographic names and words stay near 30% with HTFC — [PDF, §10](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)
- **`fcsd` crate** (Shunsuke Kanda) implements the plain front-coding dictionary from that paper. Ids are assigned in lexicographic order, the input must be sorted and unique, and a bucket size of 8 is recommended. Latest 0.2.0 (Mar 2022), MIT. A Re-Pair variant is listed as a to-do — [docs.rs README](https://docs.rs/crate/fcsd/0.1.2/source/README.md), [lib.rs](https://lib.rs/crates/fcsd)
- The earlier report's FST suggestion (BurntSushi) is the same family: a frozen, prefix-sharing, immutable dictionary — [earlier report](../../reports/Code%20index%20research%20leads.md)

### Inferences
- **Application: a frozen per-repo name dictionary.** At compaction, sort all distinct names, build an `fcsd::Set`, and use its lexicographic rank as the name id. New names since the last compaction go into a small hash interner with ids ≥ n. Lexicographic ids also make prefix queries for `find` a range scan, and make `(name_id)`-sorted site lists compress well. Est. payoff: identifiers in a 42k-symbol repo share prefixes heavily (module paths and qualifiers). So the pool's string bytes might drop to ~10–30% of raw, plus ~0 per-string overhead versus ~16–24 B per `String`/`Arc<str>`. In absolute terms this is probably low single-digit MB per repo, *not* per graph, because the pool is shared. So it matters for the first-graph 129 MB, not for the 50 MB per extra graph. Effort: low.
- **Qualifiers** (`Module.Sub`, receiver types) are the highest-redundancy strings and are a good fit for the same front-coded dictionary.
- **Site layout beats exotic structures.** With interned ids, a site is (name u32, qual u32, line u32, resolution u32) = 16 B. 650k × 16 B ≈ 10.4 MB. Sorted file-major, then by name, the line column delta-codes to ~1–2 bytes and the name column to small gaps. A per-file varint block (or Elias–Fano, already covered) gets ~4–6 B/site ≈ 3–4 MB (est.). Combined with #1/#3 sharing, those blocks are shared across versions anyway.
- **Wavelet trees / r-index / grammar compression of the repetitive collection** are the theoretically ideal tool for "42 near-identical versions". In this setting, though, block-level sharing (Q1, Q3) captures the repetition with ordinary code. These structures pay off at billions of symbols. At ~650k sites per version they would add query-time cost (rank/select per access) for MB-scale wins. This is an inference. No source measured them on code indexes.
- **LOUDS/balanced-parentheses for scope trees:** fdindex does not appear to keep ASTs or scope trees resident (facts are flattened per blob), so this probably does not apply. Verify whether any scope tree is resident.

### Gaps
- No primary measurements were retrieved for wavelet trees, r-index (Gagie, Navarro, Prezza) or RePair on source-code identifier sets. Their payoff for fdindex is unquantified.
- The fdindex name pool's actual size (distinct names, total bytes) is unknown, so the dictionary payoff cannot be fixed. Measure `distinct names` and `sum(len)` first.
- Rust succinct libraries (`sucds`, `vers-vecs`, `succinct`) are known from background knowledge only and were not checked within this budget.

## 3. Hash-consing / maximal sharing of facts across versions

### Takeaway
Maximal sharing gives large savings when data is redundant: 52–98.5% of term memory in real cases, according to a secondhand citation. It costs ~42 B per cache record (ATerm) and can be a net loss when redundancy is low. So fdindex should hash-cons at *coarse* grain: one cache entry per per-file resolved block, not per site. With ~2,900 files that cache overhead is ~120 KB, and the redundancy across nearby commits is very high.

### Cited Findings
- **Performance Modeling of Maximal Sharing** — Michael J. Steindorfer & Jurgen J. Vinju, ICPE 2016 (SPEC research proceedings p.135). — [PDF](https://research.spec.org/icpe_proceedings/2016/proceedings/p135.pdf)
  - Maximal sharing (hash-consing) keeps the invariant `x.equals(y) ⇔ x == y` through a global cache of live objects. Benefits are no duplicate clones and O(1) reference equality. Costs are the cache and extra hash/equals calls per allocation — [PDF](https://research.spec.org/icpe_proceedings/2016/proceedings/p135.pdf)
  - "In real cases memory savings between 52.20%–98.50% of term representations were observed" (citing an earlier ATerm/ASF+SDF source, not their own measurement) — [PDF](https://research.spec.org/icpe_proceedings/2016/proceedings/p135.pdf)
  - "ATerm's global cache imposes a 42 bytes-per-record memory overhead". Their MASHO profiler predicts the net effect from object redundancy profiling before any implementation work — [PDF](https://research.spec.org/icpe_proceedings/2016/proceedings/p135.pdf)
  - Maximal sharing "can have a negative net effect on memory consumption in absence of enough redundancy, due to the overhead of the global cache" — [CWI search result summary](https://ir.cwi.nl/pub/25650/25650.pdf)
- The ATerm library makes constructors always return maximally shared terms. Because terms are immutable, any "update" builds a new term — [ATerm manual](https://homepages.cwi.nl/~daybuild/daily-books/technology/1-aterm-manual/aterm-manual.pdf), [ATerm guide](https://homepages.cwi.nl/~daybuild/daily-books/technology/aterm-guide/aterm-guide.pdf)
- Filliâtre & Conchon, "Type-Safe Modular Hash-Consing", ML Workshop 2006, gives the standard typed hash-consing design (weak hash table, unique tags) — [listing](https://gallium.inria.fr/ml2006/accepted/5.html)

### Inferences
- **Application (rank 1): `Arc`-shared per-file resolved blocks.** Make a graph a vector over files of `Arc<FileBlock>`, where `FileBlock` holds that file's sites with resolutions, its out-edges, and its symbol rows, all with interned ids. Hash-cons the blocks in a per-repo weak table keyed by `(blob_id, hash of the resolution inputs it consulted)`. This is the early-cutoff key from the earlier report (rustc red-green, Zwaan et al.). Two commits that share a blob and see the same imported interfaces get the *same* `Arc`. Est. payoff: for nearby commits, ≥90% of files are byte-identical with unchanged interfaces. So the ~50 MB per extra graph falls to roughly the changed + re-resolved blocks plus a 2,900-entry pointer vector (~23 KB), plus per-view PageRank (42k × 4 B = 168 KB symbol, 2,900 × 4 B file). Plausibly 2–8 MB per extra graph (est.), so 42 graphs ≈ 129 MB + 41 × ~5 MB ≈ 0.35 GB instead of ~2.2 GB. Cache overhead at ATerm's 42 B/record × ~2,900 × (distinct versions per file) is negligible.
- **Grain matters.** Per-site hash-consing (650k entries × ~42 B cache overhead ≈ 27 MB) would cost more than it saves for unique sites. Steindorfer's warning about low redundancy applies at that grain. Per-file blocks keep the cache tiny.
- **Catch:** the unique-name fallback is a global derived fact. A block's key must include the hash of the fallback answers it used, or fallback-resolved sites must sit outside the block in a small per-view side table. Otherwise sharing could serve stale resolutions. This mirrors the Glean caveat in the earlier report.
- Hash-consing per-file blocks *is* LLAMA page sharing (Q1) with "page = file". It fits fdindex's blob-keyed design better than fixed-size pages, and needs no id-ordering work. Edges between files belong to the source file's block, so file edges and symbol edges share the same way.
- Rust: plain `Arc` plus a `HashMap<Key, Weak<FileBlock>>` is enough. The `hashconsing` crate exists (background knowledge, unverified) but is not needed.

### Gaps
- The 52–98.5% figure is secondhand inside Steindorfer & Vinju. The primary ATerm measurement (van den Brand et al., ~2000) was not retrieved.
- No paper measured hash-consing of resolved code facts across VCS versions. The per-graph estimate rests on the brief's "facts shared" note and an assumed 1–10% change rate between nearby commits. Diff the resolution sets of two adjacent cached graphs to calibrate it, as the earlier report also recommends.

## 4. Graph reordering for locality and compressibility

### Takeaway
Recursive graph bisection (BP) is the best-measured ordering for compression: ~50% fewer bits per edge than natural order on average, and 5–20% better than the best alternative (LLP, shingle). Gorder targets cache misses during traversal. For fdindex, the cheap and high-value ordering is *file-major* ids, because they localize version changes (enabling Q1/Q3 sharing) and make delta coding work. BP is a second-order refinement, worth it only if CSR + Elias–Fano are already in place.

### Cited Findings
- **Compressing Graphs and Indexes with Recursive Graph Bisection** — Laxman Dhulipala, Igor Kabiljo, Brian Karrer, Giuseppe Ottaviano, Sergey Pupyrev, Alon Shalita, KDD 2016 (arXiv 1602.08820). The arXiv page itself names no venue. KDD 2016 is the widely cited venue but was not confirmed on the pages read. — [arXiv](https://arxiv.org/abs/1602.08820), [ar5iv](https://ar5iv.labs.arxiv.org/html/1602.08820)
  - Bits per edge under BV encoding, Natural → BP: Enron 7.80 → 6.24, AS-Oregon 13.34 → 6.25, FB-NewOrlean 14.64 → 8.16, web-Google 20.08 → 4.68, LiveJournal 14.61 → 10.73, Twitter 21.56 → 11.62. The best alternative was LLP: 6.51, 7.47, 8.54, 5.13, 11.12 — [ar5iv Table 2](https://ar5iv.labs.arxiv.org/html/1602.08820)
  - Inverted indexes (bits per posting, PEF/BIC), Natural → BP: Gov2 3.12/2.52 → 2.44/1.95, ClueWeb09 4.99/4.05 → 4.34/3.50, FB-Posts-1B 10.19/9.95 → 4.18/3.61. About 22% (PEF) and 15% (BIC) better than alternatives — [ar5iv Table 3](https://ar5iv.labs.arxiv.org/html/1602.08820)
- **Gorder** — Hao Wei, Jeffrey Xu Yu, Can Lu, Xuemin Lin, "Speedup Graph Processing by Graph Ordering", SIGMOD 2016, pp. 1813–1828, DOI 10.1145/2882903.2915220. Finds a permutation that keeps nodes accessed together close in memory, to cut CPU cache misses. NP-hard, with a bounded approximation and window w=5. Reported cache-miss reductions against METIS on 8 graphs × 9 algorithms. Code at github.com/datourat/Gorder — [Unpaywall/DOI](https://unpaywall.org/10.1145%2F2882903.2915220), [code](https://github.com/datourat/Gorder)

### Inferences
- **Application A (low effort): file-major id assignment.** Give symbol ids in (file path order, then source order), and store sites and edges grouped by source file. Consequences: (a) a changed file's rows are contiguous, so page/block sharing (Q1, Q3) copies the minimum. (b) Intra-file edges become small id gaps, which is BV/Elias–Fano's favourite case. (c) File PageRank and symbol PageRank arrays become cache-friendly when iterating by file. Code graphs are strongly clustered by file and module, which is the structure BP exploits. Directory order is a cheap proxy for a bisection order.
- **Application B (medium effort): BP over the file graph only (~2,900 nodes)**, then file-major symbol ids inside that order. At this size BP runs in milliseconds. Payoff (est.): 5–20% fewer bits on compressed adjacency, per the paper's gains over the best alternative. In absolute terms that is maybe 0.1–0.5 MB per graph once edges are already compressed. Worth it only if compressed CSR is the dominant residual after sharing.
- The ordering must be stable across versions. If BP reorders on each commit, ids change and sharing breaks. Compute the order once per repo at base build and append new files at the end until the next compaction.
- Gorder's cache-miss benefit matters mostly for PageRank iterations. With 42k symbols (~168 KB per f32 vector) the working set already fits in L2/L3, so the speed effect is likely small. This is an inference: not measured.

### Gaps
- No source measured reordering on code graphs specifically.
- Rabbit Order (Arai et al., IPDPS 2016) was not retrieved within budget.
- Concrete Gorder speedup and cache-miss numbers were not retrieved (only the abstract-level claim).

## 5. Approximate / lossy representations (quantized PageRank, sketches, filters)

### Takeaway
Lossy tricks buy little here. PageRank vectors are already tiny (≤170 KB per graph), so quantizing them saves <0.1 MB per graph. Binary fuse filters (~9 bits/key at 0.39% FPR, within 13% of the lower bound) are useful for fast negative lookups (unresolved-name checks, "does any cached graph contain X"). They are a speed tool more than a memory tool. Count-min for co-change counts only matters if co-change pairs are held in memory at scale.

### Cited Findings
- **Binary Fuse Filters** — Thomas Mueller Graf & Daniel Lemire, "Binary Fuse Filters: Fast and Smaller Than Xor Filters", ACM Journal of Experimental Algorithmics 27 (2022), DOI 10.1145/3510449 (arXiv 2201.01174). Within 13% of the storage lower bound, and 4-wise variants shrink it further. Xor filters are within 23% and Bloom filters within 44% — [arXiv](https://arxiv.org/pdf/2201.01174), [ar5iv](https://ar5iv.labs.arxiv.org/html/2201.01174)
  - The reference C library's 8-bit build measures 9.04 bits/entry at FPP 0.00392 against a lower bound of 7.99 — [xor_singleheader](https://github.com/FastFilter/xor_singleheader)
  - Ports report ~9 bits/key (8-bit fingerprint, ~0.39%), ~18 (16-bit), ~36 (32-bit) — [BinaryFuseFilter NuGet](https://www.nuget.org/packages/BinaryFuseFilter)
  - Binary fuse filters are static: built once over a fixed key set — [arXiv](https://arxiv.org/pdf/2201.01174)

### Inferences
- **PageRank quantization: skip.** Symbol PR 42k × 4 B = 168 KB, file PR 2,900 × 4 B = 11.6 KB per graph. u16 saves ~90 KB per graph, ~3.7 MB across 42 graphs (<0.2% of RSS). Not worth the ranking risk.
- **Binary fuse filter application:** one static filter per repo of all defined names (42k keys × 9 bits ≈ 47 KB) lets the resolver and `find` reject unknown names without probing hash maps. Also a filter per cached graph over its set of resolved target ids, to skip graphs in cross-worktree queries. Memory payoff ~0. Speed payoff unmeasured. Effort: low. The `xorf` Rust crate implements binary fuse filters (background knowledge, not verified in this session).
- **Count-min for co-change:** worthwhile only if fdindex holds a dense file×file co-change map resident. 2,900² pairs is the worst case, but real co-change maps are sparse. Measure the co-change table size before considering it. No source was consulted on count-min specifically.

### Gaps
- No academic source on rank stability under PageRank quantization was retrieved. The "skip" verdict rests on size arithmetic alone.
- Count-min sketch and co-change compression were not researched within the tool budget.
- The `xorf` crate's API and status were not verified.
