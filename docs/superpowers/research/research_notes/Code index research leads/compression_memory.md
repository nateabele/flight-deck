# Compression, memory-efficient representations and version-aware deduplication for fdindex

Scope: cut the memory (resident graph cache) and disk (per-repo SQLite store) footprint of fdindex, which holds many near-identical versions (commits and worktrees) of the same repositories. Baseline figures used below come from the assignment brief: 650k reference strings per graph; first graph about 129 MB resident; each additional commit's graph about 50 MB; 42 cached graphs give 1.8–2.4 GB RSS against a 1.5 GB budget; store is 222 MB for 85 worktrees on 83 commits, of which about 54 MB is per-commit path→blob tree maps (about 2,900 entries each).

All "% saved" numbers in the Inferences sections are back-of-envelope estimates derived from those baseline figures. They are not measurements. Per the user's perf rule, each one must be measured on the live daemon before it is reported as a finding.

Ranking by payoff/effort (summary of the Inferences below, low-hanging fruit first):

| # | Change | Target | Est. payoff | Effort | Crates |
|---|---|---|---|---|---|
| 1 | Delta-encode per-commit tree maps against a parent commit (or dedup by git tree id), and intern paths/blob ids to integers | 54 MB tree-map share of the store | ~90–97% of the 54 MB (to ~2–5 MB) | Low–medium (schema + one read path) | rusqlite only |
| 2 | Intern reference names to u32 ids in one per-repo (or per-daemon) pool shared by all graphs | String share of every graph | Likely tens of MB per graph; ~90% of string bytes | Low–medium | lasso, string-interner |
| 3 | Fix allocator retention: arena per graph and/or mimalloc with low purge delay, plus `malloc_zone_pressure_relief` after eviction | Gap between budget (1.5 GB) and RSS (1.8–2.4 GB) | Could close most of the 0.3–0.9 GB gap | Low (allocator swap) to medium (arena) | mimalloc, bumpalo |
| 4 | Replace HashMap/Vec-of-struct graph storage with CSR (sorted offsets + targets as u32), per-node sorted adjacency | File edges and resolution maps | ~50–80% of edge storage | Medium | none needed; sucds/sux optional |
| 5 | Share resolved-graph pieces between commits (persistent/structurally shared maps; only overlay differences cost memory) | ~50 MB per extra commit graph | Large (most of the 50 MB) if most resolutions are unchanged | High | im / rpds, or custom two-level layout |
| 6 | Compress postings (symbol→ref sites) with Elias–Fano / Stream VByte / Roaring | Reference-site lists | Moderate; mainly matters after #2 and #4 | Medium | sucds, roaring, stream-vbyte |
| 7 | SQLite tuning (WITHOUT ROWID, integer packing, sqlite-zstd) or move immutable blob facts to an mmap'd flat file (rkyv / fst) | Remaining ~168 MB of store; plus cold-start RAM | 50–75% of blob-fact bytes with zstd; RAM win with mmap | Medium–high | sqlite-zstd, rkyv, fst |

## 1. String interning, symbol tables and compact string pools

### Takeaway
Interning the 650k heavily repeated reference names into one shared pool with 4-byte ids is the cheapest large win on graph memory; for an immutable, sorted, on-disk dictionary of all names an FST (fst crate) gives strong compression and mmap access, but it cannot be appended to.

### Cited Findings
- lasso provides `Rodeo` (single-threaded, both lookup directions), `ThreadedRodeo` (thread-safe; "Most" memory), `RodeoReader` (frozen, contention-free, str→key and key→str) and `RodeoResolver` (frozen, key→str only, "Least" memory). It uses hashbrown's raw-table API to reduce memory use, and custom key types can wrap a `u32`. — [lasso README](https://github.com/Kixiron/lasso)
- lasso benchmarks (Criterion, Ryzen 9 3900X, Rust 1.44.1): `Rodeo::resolve` ≈ 1.93 µs per benchmark batch; `ThreadedRodeo::resolve` ≈ 54.3 µs on 1 thread and ≈ 364 µs on 24 threads, against ≈ 4.3 µs for `RodeoReader` and ≈ 3.9 µs for `RodeoResolver` on 24 threads. Freezing a threaded interner into a reader removes contention. — [lasso README](https://github.com/Kixiron/lasso)
- string-interner's default backend uses a 4-byte symbol with one contiguous buffer; its BufferBackend packs strings varint-length-prefixed into one buffer ("smallest memory, slower resolve"). ustr uses an 8-byte pointer handle and a global cache. — [internity COMPARISON.md (third-party crate's docs)](https://docs.rs/crate/internity/0.2.0/source/docs/COMPARISON.md)
- One third-party benchmark (single-threaded reuse) put string-interner at ≈100 µs, ustr ≈197 µs, lasso ≈238 µs for the same workload; ranking shifts with string length, corpus size, hit ratio and thread count. These are one crate author's numbers, not independent. — [internity PERF.md](https://docs.rs/crate/internity/0.2.0/source/docs/PERF.md)
- fst (BurntSushi, 2015): ordered sets/maps as finite state transducers. Measured sizes vs. plain text: 49M DOI URLs 2800 MB → 113 MB (4.0%, smaller than gzip's 176 MB); 15.8M Wikipedia titles 384 MB → 157 MB (40.9%); 3.5M Gutenberg terms 41 MB → 22 MB (53.7%); 119k dictionary words 1100 KB → 324 KB (29.4%). Gains are largest when keys share prefixes. — [Gallant, "Index 1,600,000,000 Keys with Automata and Rust"](https://burntsushi.net/transducers/)
- fst constraints: keys must be inserted in lexicographic order; a built FST is immutable; `Set::from_path` memory-maps the file so queries need not load it into RAM (marked `unsafe` because of mmap aliasing rules). Building 1.6B URLs took 82 min with ≈56 MB max memory from sorted input. — [Gallant](https://burntsushi.net/transducers/)
- Sourcegraph found Go maps cost roughly 40 bytes per entry and replaced a large ngram map with two sorted slices + binary search, cutting that structure from 15 GB to 5 GB (~67%). — [Sourcegraph, "Zoekt memory optimizations for Sourcegraph Cloud"](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)

### Inferences
- Application (fdindex): reference names are stored per site as name string + qualifier + line. If each name is an owned `String` in the resolved graph, cost per site is about 24 B header + a heap allocation (macOS malloc rounds small allocations up to 16-byte quanta) — roughly 40–60 B per name. For 650k names that is about 26–40 MB per graph. Replacing them with a `u32` id costs 2.6 MB plus one copy of each distinct name. Code identifiers repeat heavily (the brief says so), so distinct names are likely tens of thousands, i.e. well under 1–2 MB of pool. Estimated saving: ~90% of name bytes, i.e. plausibly 20–35 MB of the ~50 MB per extra graph if names are currently cloned per graph. If names are already `Arc<str>` shared with the blob facts, the saving is the 16-byte fat pointer → 4-byte id plus refcount traffic, i.e. smaller (~8 MB/graph). Measure first: count owned `String`/`Arc<str>` in a graph with a heap profiler (e.g. `heaptrack`-equivalent or dhat-rs) before committing.
- Design: one interner per repository (not per graph) so every commit's graph uses the same ids; then resolutions, edges and postings can all be plain integer arrays and can be compared/shared across commits (prerequisite for #5). Intern the qualifier too, and store `(name_id: u32, qual_id: u32, line: u32)` = 12 B per site, versus three heap-backed fields.
- Crate choice: lasso `Rodeo` while building, then convert to `RodeoReader` for concurrent query threads (contention-free per the README numbers). string-interner's BufferBackend if pool memory matters more than resolve speed. Persist the pool in SQLite as a `names(id INTEGER PRIMARY KEY, s TEXT UNIQUE)` table so ids are stable across daemon restarts and blob facts can store ids instead of strings (also shrinks the store).
- An FST is a good fit for a frozen, sorted, on-disk name dictionary (symbol search by prefix/fuzzy, mmap'd, near-zero resident cost), but not for the mutable interner, because new names arrive on every reindex. A two-tier design (immutable FST of names as of the last compaction + small in-memory delta interner) mirrors Lucene's segment model.
- Effort: low–medium. Payoff/effort ratio is the best of the in-memory items.

### Gaps
- I found no independent benchmark comparing lasso, string-interner and ustr on memory under identical conditions; the only comparison is a third-party crate's own docs.
- I did not fetch Lucene/Tantivy term-dictionary design docs (front-coded blocks + FST index); their sizes for code identifiers are unmeasured here.
- The current Rust type of names in fdindex's graph (owned `String` vs `Arc<str>`) is unknown to me, so the per-graph saving is a range, not a number.

## 2. Compressed graph representations (WebGraph/BV, k²-trees, CSR + gaps, Elias–Fano, succinct structures)

### Takeaway
Full WebGraph/BV compression reaches ~3 bits per link on web graphs and now has a Rust implementation, but it is designed for huge, static graphs; for a graph of ~2,200 files and ~650k reference sites rebuilt per view, a plain CSR layout with u32 ids (optionally Elias–Fano offsets) captures most of the win at far lower effort.

### Cited Findings
- Boldi & Vigna, "The WebGraph Framework I: Compression Techniques," WWW 2004: compresses the WebBase graph (118M nodes, 1G links) to as little as 3.08 bits per link, and its transpose to 2.89 bits per link, using reference compression (copying from similar earlier adjacency lists), interval encoding and gap codes on locality-ordered node ids. — [WWW 2004 proceedings PDF](https://archives.iw3c2.org/www2004/proceedings/docs/1p595.pdf); figures via [search summary of the paper](https://vigna.di.unimi.it/algoweb/WebGraph.pdf)
- Fontana, Vigna & Zacchiroli, "WebGraph: The Next Generation (Is in Rust)," WWW '24 Companion (2024): a Rust rewrite (crate `webgraph`) with large performance gains over the Java version, motivated partly by JVM limits on very large graphs. It is part of a Rust ecosystem (sux, dsi-bitstream, epserde, mem_dbg) presented at FOSDEM 2024. — [publication record](https://researchportal.ip-paris.fr/en/publications/webgraph-the-next-generation-is-in-rust/); [webgraph crate docs](https://docs.rs/webgraph/0.1.1); [FOSDEM 2024 slides](https://archive.fosdem.org/2024/events/attachments/fosdem-2024-3662--serde-memdbg-sux-dsi-bitstream-webgraph-a-rust-ecosystem-for-large-graph-processing/slides/22353/FOSDEM_2BcnJwz.pdf)
- Vigna, "Quasi-succinct indices," WSDM 2013 (arXiv 1206.4300, 2012): replaces gap compression with Elias–Fano coding of monotone sequences, giving expected constant-time random access and skipping; Elias–Fano uses less than half a bit per element more than the information-theoretic minimum for a monotone sequence with the same bounds. — [arXiv](https://arxiv.org/abs/1206.4300); [Lucene EliasFanoEncoder javadoc](https://lucene.apache.org/core/4_7_2/core/org/apache/lucene/util/packed/EliasFanoEncoder.html)
- Sourcegraph Zoekt: replacing a hash map with sorted arrays (~67% saving), splitting 64-bit keys into two 32-bit halves (5 GB → 3.5 GB, ~30%), and trimming over-allocated slices to exact size (~500 MB) together with other changes cut live heap from 22 GB to 4 GB (~82%) with no measurable latency change. — [Sourcegraph blog](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)

### Inferences
- Application (fdindex): the per-view graph has three parts: file→file edges (small: ~2,200 nodes), symbol reference resolutions (~650k sites → target symbol), and PageRank scores (one f32/f64 per node). Only the resolutions are large.
- Recommended layout (CSR): number files and symbols densely with u32 ids; store `offsets: Vec<u32>` (n+1) and `targets: Vec<u32>` sorted per source, for both directions (callees and callers / importers), built once per graph with a counting sort. Lookup of callers/callees is a slice. Versus a `HashMap<SymbolId, Vec<SiteId>>` (each Vec = 24 B header + separate allocation, plus ~40+ B per map entry by analogy to the Zoekt Go measurement), CSR removes per-node allocations; estimated 50–80% saving on edge/resolution storage and far fewer malloc calls (which also helps #3). Effort: medium.
- Next step only if CSR is still too big: Elias–Fano for the `offsets` array and for per-node sorted target lists (sucds `EliasFano` or `sux` crate). On 650k entries with u32 universe this is roughly log2(universe/n)+2 bits per element, i.e. ~10–14 bits instead of 32 — a further ~55–65% on those arrays, at the cost of slower random access. Effort: low once CSR exists.
- BV/WebGraph compression and k²-trees: not recommended now. Their gains depend on locality-ordered ids and on very large graphs; the build cost per view rebuild and the modest graph size make them poor payoff/effort. The `webgraph` crate is a credible option if fdindex ever holds a single machine-wide graph across all repos.
- Trim to exact capacity (`shrink_to_fit` / build into exact-size boxed slices) after graph construction; Zoekt saved ~500 MB that way. Trivial effort.

### Gaps
- I did not retrieve bits-per-link figures from the 2024 Rust WebGraph paper, nor k²-tree measurements (Brisaboa, Ladra, Navarro) or Navarro's "Compact Data Structures" (2016) benchmarks; these remain unverified here.
- No published measurement for compressed-graph techniques on code reference graphs (as opposed to web/social graphs) was found.

## 3. Postings / ID-list compression (Roaring, PForDelta, SIMD-BP128, Stream VByte, Elias–Fano)

### Takeaway
Proven, fast codecs exist with Rust crates; but for fdindex the symbol→reference-site lists are short and per-graph, so integer ids + CSR give most of the win, and these codecs are a second-order improvement (and Roaring is best kept for set operations such as "files changed between commits").

### Cited Findings
- Lemire & Boytsov, "Decoding billions of integers per second through vectorization," Software: Practice and Experience 2015 (arXiv 2012): SIMD bit-packing (SIMD-BP128) and SIMD-FastPFOR decode billions of integers per second. — [dblp listing of Lemire's papers](https://dblp1.uni-trier.de/pers/hg1/l/Lemire:Daniel); [arXiv 1209.2137 referenced as title in search results]
- Lemire, Kurz & Rupp, "Stream VByte: Faster byte-oriented integer compression," Information Processing Letters 2018: stores control bytes separately from data bytes so decoding can use SIMD shuffles. (Author list conflict: my recollection is Lemire, Kurz & Rupp; one search summary said Mula & Lemire — check the paper.) — [Lemire, Waterloo 2018 slides](https://uwaterloo.ca/data-systems-group/sites/default/files/uploads/documents/lamire-waterloo2018.pdf)
- Roaring bitmaps (Chambi, Lemire, Kaser, Godin, SPE 2016; Lemire et al., "Roaring Bitmaps: Implementation of an Optimized Software Library," SPE 2018, arXiv 1709.07821): partitioned into 2^16-value chunks stored as arrays, bitmaps or runs. Lemire's slides report membership-cost of 2.6 and 0.16 cycles per value on census1881 and weather datasets, the lowest among Roaring, bitset, array and hash table. — [arXiv 1709.07821](https://ar5iv.labs.arxiv.org/html/1709.07821); [Waterloo slides](https://uwaterloo.ca/data-systems-group/sites/default/files/uploads/documents/lamire-waterloo2018.pdf)
- Elias–Fano (quasi-succinct) gives near-optimal space with constant-time random access and skipping, which gap codes lack. — [Vigna, arXiv 1206.4300](https://arxiv.org/abs/1206.4300)
- Zoekt kept filename postings compressed until needed and cut that structure from 3.3 GB to 1.1 GB (~67%). — [Sourcegraph blog](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)

### Inferences
- Application (fdindex): after interning (#1) a reference site is a small tuple of integers. Sorting sites by (target symbol, file id, line) makes each symbol's site list a monotone sequence of file ids with small line gaps — ideal for delta + Stream VByte (crate `stream-vbyte`) or Elias–Fano (crate `sucds`). Expected: 12 B/site → roughly 3–5 B/site, i.e. 650k sites from ~8 MB to ~2–3 MB per graph. Worth it only once the larger items are done; effort medium.
- Zoekt's "keep compressed until needed" is the useful pattern: keep cold graphs (not the active view) in compressed form inside the LRU and decode on demand; this lets the byte budget hold more graphs.
- Roaring (crate `roaring`) suits sets of file ids or blob ids: "which files differ between commit A and its parent," "which files in this view reference symbol X," and set unions/intersections across views. It is a natural representation for the overlay deltas in #4/#5.

### Gaps
- I did not retrieve exact throughput numbers from the Stream VByte or SIMD-BP128 papers; the "billions per second" claim is from the paper title, not a table I read.
- No measurement of these codecs on code-index postings specifically was found.

## 4. Version-aware / multi-version indexing (versioned collections, deltas, persistent structures, Merkle dedup)

### Takeaway
Both the research literature (two-level versioned indexes) and GitHub's production code search say the same thing: index each unique content once (keyed by blob id — fdindex already does this) and represent each version as a small difference from a parent. fdindex's per-commit full path→blob maps and per-commit full resolved graphs violate this; delta-encoding the tree maps is the single best disk win, and sharing graph pieces is the biggest (but hardest) memory win.

### Cited Findings
- GitHub Blackbird (2023): the index is sharded by git blob id, which deduplicates content and spreads load evenly. The corpus of ~45M repos, 115 TB, 15.5B documents reduces to ~28 TB of unique content after dedup and delta indexing; the full index incl. ngram indices and compressed content is ~25 TB. — [GitHub blog, "The technology behind GitHub's new code search"](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
- Blackbird models repositories as a delta tree: each repo is crawled by diffing against its parent in the tree, so only unique blobs are fetched, and delta encoding also compacts metadata such as the paths, branches and repositories where a document appears. Delta indexing cut documents to crawl by over 50% and a full re-index from ~36 h to ~18 h. The ingest order comes from a minimum spanning tree over a repository-similarity graph (built with a logarithmic-space "geometric filter"); an approximate MST gives ~90% of the delta-compression benefit. — [GitHub blog](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
- He, Zeng & Suel, "Improved index compression techniques for versioned document collections," CIKM 2010 (DOI 10.1145/1871437.1871594): a two-level index — a first-level inverted index with one posting per document if any version contains the term, plus a second level of per-(term, document) bit vectors marking which versions contain it. They adapt DIFF (postings for changes only) and MSA (multiple-sequence-alignment "virtual documents" shared across versions) into two-level forms (2-DIFF, 2-MSA, 2R-MSA with reordering) and show index size is bounded by the amount of change between versions, achieving improvements in both size and query speed over prior methods. The model assumes linear history (no branches). — [paper PDF](https://research.engineering.nyu.edu/~suel/papers/version.pdf); [CIKM 2010 record](https://ir.webis.de/anthology/2010.cikm_conference-2010.128)
- He, Yan & Suel, "Compact full-text indexing of versioned document collections," CIKM 2009 — the predecessor work. — [CIKM 2009 record](https://ir.webis.de/anthology/2009.cikm_conference-2009.45/)
- The `im` crate's HashMap is a HAMT, OrdMap a B-tree, Vector an RRB tree. Cloning bumps only the root's refcount; a modification clones only the nodes on the changed path; sole-owner mutations happen in place. Nodes hold up to 64 values. The `Arc` version is ~20–25% slower than `im-rc`. — [im crate docs](https://docs.rs/im/latest/im/)

### Inferences
- Application A — per-commit path→blob maps (54 MB, ~650 KB per commit, i.e. ~220 B per entry): this is ~83 full copies of a ~2,900-entry map that differs by a few entries per commit.
  - Option A1 (simplest, recommended): store a full snapshot only for "keyframe" commits (e.g. the first commit seen, then every N-th or when the diff exceeds X%) and, for every other commit, store `(commit, parent_commit)` plus only the changed rows `(path_id, blob_id | tombstone)`. Resolving a commit's tree = keyframe + replay of ≤N small deltas (or materialize once into the in-memory view). With a few changed files per commit, storage drops from 83 × 2,900 ≈ 241k rows to ~2,900 × keyframes + a few hundred delta rows. Estimate: ~90–97% of the 54 MB (to ~2–5 MB). Effort: low–medium (one table, one read path, use `git diff-tree` or compare tree ids to compute deltas).
  - Option A2 (git-native Merkle dedup): store directory tree objects keyed by git tree id (`tree_id → [(name, child_tree_or_blob_id)]`), exactly as git does; a commit row stores only its root tree id. Unchanged directories are shared automatically across all commits and branches (handles forks/branches, which the Suel model does not). Saving similar to A1 for small diffs, plus no keyframe policy. Effort: medium (recursive resolution; could even read trees straight from the git object database and store nothing).
  - Combine either with interning: a `paths(id, path)` table and 4-byte/8-byte blob-id references in a `WITHOUT ROWID` table keyed `(commit_id, path_id)` shrink each remaining row from ~220 B to ~15–25 B.
- Application B — resolved graphs per commit (~50 MB each beyond the first): GitHub's principle "pay only for what's unique" applied to memory means a commit's graph should be the base graph plus an overlay of the files whose blob changed and the resolutions those changes affect. Two implementation routes:
  - B1 (persistent structures): hold resolution maps in `im::OrdMap`/`HashMap` (or `rpds`) keyed by interned ids; derive commit N+1's graph by cloning commit N's graph (O(1)) and applying only the affected entries. Memory per extra graph ≈ changed paths × node size (64-entry nodes) rather than the whole map. Caveat: HAMT/B-tree nodes carry pointer and refcount overhead per node, so a single graph is larger than CSR; the win comes only from sharing across many commits (fdindex has 42–85 of them, so it should pay).
  - B2 (two-level, Suel-style): one shared "union graph" per repository containing every edge/resolution seen in any cached commit, plus per-commit bitsets (Roaring) over edge ids saying which are live in that view. Edges that never change are stored once; each extra view costs one bitset (~650k bits ≈ 80 KB uncompressed, far less with Roaring when most bits are set in long runs). This is the closest analogue of the two-level versioned index and could shrink ~50 MB per extra graph to well under 1 MB plus the truly new edges. PageRank must still be computed per view (one f32 array per view, ~9 KB for 2,200 files). Effort: high (resolution must be incremental and bitset-aware).
- Prerequisites for B: stable integer ids across commits (interning, #1) and CSR/array-based storage (#2). Do those first.

### Gaps
- I did not extract the exact size-reduction tables from the He/Zeng/Suel 2010 paper (Wikipedia and Ireland datasets); the paper states improvements in size and speed but I did not read the numbers.
- I did not retrieve Berberich et al., "A Time Machine for Text Search" (SIGIR 2007), nor persistent B-tree measurements; they are untested leads.
- No published measurement of memory cost per HAMT node in `im` was found (docs give no per-node byte figures).
- How much of fdindex's resolution set actually changes between consecutive commits is unmeasured; it determines the B1/B2 payoff and should be measured (diff resolution sets of two adjacent commit graphs).

## 5. Allocator behaviour (macOS malloc retention, mimalloc/jemalloc, pressure relief, arenas)

### Takeaway
Freed memory is commonly kept by allocators for reuse rather than returned to the kernel, and on macOS RSS may not even reflect pages that were released; the fix is a combination of (a) explicit release calls (`malloc_zone_pressure_relief` on macOS), (b) an allocator with tunable purging (mimalloc), and (c) arena-per-graph allocation so eviction frees whole regions. Measurement must use `footprint`/`vmmap`, not RSS alone.

### Cited Findings
- General mechanism: memory freed through malloc is typically retained by the allocator for reuse, not returned immediately; the kernel reclaims it mainly under memory pressure. — [Swift forums thread on RSS vs heap](https://forums.swift.org/t/swift-rss-memory-consumption-is-much-greater-than-heap-memory/58837)
- On macOS, a Go issue reports that memory the Go scavenger released did not show up as reduced RSS in Activity Monitor or Instruments, i.e. RSS on macOS can overstate live memory after release (MADV_FREE-style lazily reclaimed pages). — [golang/go issue 29844](https://golang.org/issue/29844)
- A Rust code-graph tool (`codebase-graph`) calls `malloc_zone_pressure_relief` on macOS and `malloc_trim` on glibc Linux to return unused pages after large transient work. — [codebase-graph rss.rs source](https://docs.rs/crate/codebase-graph/1.5.1/source/src/db_writer/rss.rs)
- mimalloc (Leijen, Zorn, de Moura, "Mimalloc: Free List Sharding in Action," MSR-TR-2019-18, APLAS 2019): free lists sharded per page; the README says it usually uses less memory than other allocators across its benchmarks, with up to 25% more in the worst case. — [MSR publication](https://www.microsoft.com/en-us/research/publication/mimalloc-free-list-sharding-in-action); [mimalloc docs](https://microsoft.github.io/mimalloc/)
- One crate's docs claim mimalloc v3 raised the default purge delay from 10 ms to 1000 ms and that a dropped 2 GB transient heap stayed resident at the default, while a lower `MIMALLOC_PURGE_DELAY` reduced RSS sharply. Only that crate's own measurement supports this; verify before relying on it. — [nordisk-alloc docs](https://docs.rs/crate/nordisk-alloc/latest)

### Inferences
- Application (fdindex): the 0.3–0.9 GB overshoot of the 1.5 GB budget is consistent with retention after eviction, but it is not yet established. First measure: after evicting graphs, compare `footprint <pid>` / `vmmap --summary <pid>` (dirty vs. reclaimable) against the LRU's accounted bytes, then call `malloc_zone_pressure_relief(NULL, 0)` and measure again. If RSS falls sharply, retention is confirmed. Effort: very low (one FFI call after each eviction batch; the `libc`/`mach2` crates expose it, or declare it `extern "C"`).
- Allocator swap: `mimalloc` crate as `#[global_allocator]`, with `mi_option_purge_delay` set low (e.g. 0–10 ms) and periodic `mi_collect(true)` after eviction. Effort: low. Measure with the same footprint protocol; mimalloc's worst case is +25% memory, so it is not automatically better.
- Arena per graph (`bumpalo::Bump`, or a typed arena): allocate all of a graph's nodes/edges/strings in one arena and drop the arena on eviction, which frees a few large regions instead of millions of small blocks — fragmentation cannot strand pages across graphs. CSR (#2) has the same effect even without bumpalo, since a graph becomes a handful of large `Vec`s, which macOS malloc serves from the large-allocation path (mmap-backed) and returns to the OS on free. This also makes the LRU's byte accounting exact (sum of Vec capacities). Effort: medium for bumpalo (lifetimes leak into types); CSR gets this for free.
- Recommended order: (1) measure with footprint + pressure relief; (2) CSR/large-Vec layout; (3) mimalloc only if fragmentation persists.

### Gaps
- I found no authoritative, published measurement of macOS libmalloc retention for Rust workloads, nor of `malloc_zone_pressure_relief` effectiveness; the evidence is a Go issue and a crate's source code.
- jemalloc/snmalloc purging behaviour on macOS was not researched within the tool budget.
- The mimalloc v3 purge-delay claim comes from one crate's docs and is unverified against mimalloc's own changelog.

## 6. SQLite-side tuning vs. custom flat files

### Takeaway
sqlite-zstd gives 50–95% size reductions with transparent row-level dictionary compression for rows of ≥15–20 bytes; but for immutable, content-addressed blob facts a memory-mapped flat file (rkyv zero-copy, or fst for sorted keys) avoids both deserialization and per-row SQLite overhead, and integer packing via interning shrinks rows before any compression.

### Cited Findings
- sqlite-zstd (phiresky, 2022): groups rows into chunks via a `dict_chooser` expression, trains a zstd dictionary per chunk (default limited to 1% of data size), compresses each row with it, and exposes the table through a view with triggers so application code is unchanged; compression runs incrementally via `zstd_incremental_maintenance`. Compressed rows omit zstd magic/checksum/size. — [phiresky blog, "sqlite-zstd"](https://phiresky.github.io/blog/2022/sqlite-zstd/)
- Measured: a 7.6 GB database shrank ~75% (whole-file compression got ~90% but was not queryable; app-level per-row compression ~23%); IMDb `title.basics` 2.0 GB → 528 MB (~74%); a user's 800 MB database → 72 MB (~91%). Random SELECTs were faster than uncompressed; sequential SELECTs about 250k/s and somewhat slower; INSERTs slightly slower; random UPDATEs much slower. Needs average row size of at least ~15–20 bytes; gains little on ~30–50 kB rows. — [phiresky blog](https://phiresky.github.io/blog/2022/sqlite-zstd/)
- fst maps can be memory-mapped and queried without loading into RAM, but require sorted input and are immutable once built. — [Gallant](https://burntsushi.net/transducers/)
- Zoekt considered mmap as future work, letting the OS page cache hold index data instead of the heap. — [Sourcegraph blog](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)
- Blackbird stores a compressed copy of unique content alongside the index; content-addressing by blob id makes stored items immutable. — [GitHub blog](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)

### Inferences
- Application (fdindex), in order:
  1. Interning first (#1): replace name/qualifier strings in blob-fact rows with integer ids and the tree-map paths with path ids (#4 A). This shrinks rows before any compression and is required anyway for the graph work. Estimated: blob-fact rows from ~30–50 B to ~10–15 B each.
  2. `WITHOUT ROWID` for tables with a natural composite primary key (`(blob_id, kind, seq)`, `(commit_id, path_id)`): stores rows in the primary-key B-tree only, removing the separate rowid B-tree and the duplicated key in a secondary index. Typical saving is the size of the secondary index (often 30–50% of such tables) — from SQLite's documented design, not a measurement I retrieved.
  3. Pack each blob's facts into one row (a BLOB column holding a varint/zigzag-encoded array of `(name_id, qual_id, line_delta)`), since facts are always read per blob. This turns thousands of tiny rows into one row per blob, which also makes sqlite-zstd effective (rows become large enough) — or just zstd the BLOB in application code with a shared trained dictionary (`zstd` crate dictionary API). Estimated 60–80% of the blob-fact share of the 222 MB store, combining row overhead removal and compression; must be measured.
  4. Flat file only if needed: because blob facts are immutable and keyed by blob id, they fit an append-only, mmap'd segment file of rkyv-archived records with an index (fst map blob_id → offset, or a sorted array). Benefits: zero-copy reads, no per-row SQLite overhead, page cache instead of heap (cold graphs cost nothing resident). Costs: own compaction/GC and crash safety. Effort: high; do only if SQLite remains the bottleneck after steps 1–3.
- Page size: larger pages (e.g. 8–16 KB) help with packed BLOB rows; with tiny rows the default 4 KB is fine. Unmeasured.

### Gaps
- I did not retrieve SQLite's own documentation or benchmarks for WITHOUT ROWID size savings or page-size effects; the percentages above are estimates from the design.
- No published benchmark of rkyv-over-mmap vs. SQLite for immutable record lookups was retrieved.
- The split of the remaining ~168 MB of the store (blob facts vs. indexes vs. freelist) is unknown; `sqlite3_analyzer` (or `dbstat` virtual table) on one repo DB would give per-table/per-index sizes and should be run before choosing among steps 1–4.
