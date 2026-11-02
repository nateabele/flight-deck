# Reducing the on-disk footprint of a versioned code-fact store (fdindex)

Scope note: this extends `reports/Code index research leads.md`, which already covers tree-map delta encoding / git tree-id dedup, sqlite-zstd, varint-BLOB fact packing, the `fst` crate, rkyv mmap files, Blackbird and Suel's two-level index. Items below either are new techniques or add new measured evidence to those items. Baseline (from the brief): 222 MB per repo DB for 85 worktrees on 83 commits of a ~2,900-file repo; ~54 MB tree maps; ~168 MB is everything else, and its split across tables/indexes is **unmeasured**. Every fdindex payoff below is an estimate, not a measurement on fdindex.

Ranked summary (payoff / effort, all fdindex numbers estimated):

| # | Technique | Source evidence (measured, in the source) | fdindex application | Est. payoff | Effort |
|---|---|---|---|---|---|
| 1 | Measure first: `sqlite3_analyzer`/`dbstat` per table **and per index** | — | Find out whether the `name` index, row overhead or payload dominates the ~168 MB | Decides 2–6 | Hours |
| 2 | Per-blob columnar "fact chunk": dictionary ids for names/qualifiers, delta + bit-packed lines, chosen per chunk by sampling (BtrBlocks cascade) | BtrBlocks: integer columns 2.46× vs Parquet 1.45× (TPC-H); 5.28× combined on Public BI without any general-purpose codec; decompresses 2.6–3.8× faster than Parquet variants | Replace one-row-per-reference with one BLOB per (blob, lang, parser) holding column chunks | Fact payload 3–6× smaller than row storage | Days–1 week |
| 3 | Delta facts against the same path's previous blob ("free" resemblance detection) | Finesse/Odess show resemblance detection + delta compression is the costly step in generic dedup; fdindex gets the base for free from git history | Store edited blob's fact chunk as a diff vs parent blob's chunk (or zstd with the parent chunk as a dictionary) | Large across 83 commits if most edits touch few symbols | ~1 week |
| 4 | Drop or narrow secondary indexes; prefix-compress keys | RocksDB: key prefix encoding saved 3–17%; shared dictionary +3%; LSM ~50% less space than InnoDB B-tree | Name lookup via a separate sorted name→blob postings table (or the FST already proposed) instead of a SQLite index over every reference row | Index share likely large (unmeasured) | Days |
| 5 | FSST for any strings that remain un-interned | FSST: 2.28× average on dbtext (LZ4 1.70×), random access to single strings, symbol table built from a few tens of KB sample | Paths, qualifiers, signatures stored as strings | ~2× on the remaining string bytes | Days (Rust: `fsst-rs` exists, unverified) |
| 6 | Trained zstd dictionary per fact type | zstd docs: gains are "dramatic" on ~1 KB records and concentrated in the first few KB; RocksDB measured +3% on top of block compression | Only after 2 — dictionary over packed chunks, per language | 10–40% over plain zstd on small chunks (unverified) | Low |
| 7 | Content-defined chunking / Merkle-DAG (FastCDC, ForkBase POS-tree, prolly trees) | FastCDC: chunking speed up 3–12× over prior CDC (TPDS 2020); dedup loss ≤~15% worst case before normalized chunking | Only for *large* per-commit structures (tree maps, graphs). Blob facts are already content-addressed, so CDC adds little | Overlaps with tree-id dedup already covered | Medium–high; skip unless tree-id dedup is rejected |
| 8 | LSM / immutable segment files instead of SQLite B-tree | RocksDB CIDR 2017: ~50% less space than InnoDB on the same production data | fdindex is append-only + immutable: write sorted, compressed, never-updated segment files; compaction is trivial | 20–50% on the B-tree overhead share | High (re-platforms storage) |

## Columnar and lightweight compression for immutable fact tables

### Takeaway
Lightweight, per-column encodings (dictionary, frame-of-reference + bit-packing, delta, RLE, FSST for strings), chosen per block by sampling and cascaded, get compression comparable to Parquet+zstd while decompressing several times faster. For fdindex, the analogous move is to stop storing one SQLite row per reference and store one columnar "fact chunk" per blob; integer line numbers and interned ids compress far better as columns than as interleaved rows.

### Cited Findings
- **BtrBlocks** — Kuschewski, Sauerwein, Alhomssi, Leis, *BtrBlocks: Efficient Columnar Compression for Data Lakes*, Proc. ACM Manag. Data 1(2), Art. 118, SIGMOD 2023 ([PDF](https://www.cs.cit.tum.de/fileadmin/w00cfj/dis/papers/btrblocks.pdf), DOI 10.1145/3589263). Combines RLE, dictionary, frequency encoding, FOR + bit-packing (SIMD-FastPFOR), FSST for strings, Roaring bitmaps for NULLs, and a new Pseudodecimal encoding for doubles, cascaded recursively — [PDF](https://www.cs.cit.tum.de/fileadmin/w00cfj/dis/papers/btrblocks.pdf)
- BtrBlocks picks a scheme per block by compressing a sample (~1% of the data, drawn as several small runs to keep locality) with each viable scheme and choosing the highest observed ratio — [PDF](https://www.cs.cit.tum.de/fileadmin/w00cfj/dis/papers/btrblocks.pdf)
- Measured compression ratios (Table 2): Public BI combined 5.28× (Parquet 3.37×, Parquet+Snappy 4.79×, Parquet+Zstd 6.05×); TPC-H combined 3.79× (Parquet 1.69×, +Zstd 3.41×). Integers: TPC-H 2.46× vs Parquet 1.45× and Parquet+Zstd 1.74×; PBI 6.70× vs Parquet+Zstd 6.97×. Strings: PBI 11.32× vs Parquet+Zstd 17.13× (zstd wins on strings) — [PDF](https://www.cs.cit.tum.de/fileadmin/w00cfj/dis/papers/btrblocks.pdf)
- BtrBlocks "decompressed 2.6×, 3.6× and 3.8× faster than Parquet" variants in their S3 scan evaluation — [PDF](https://www.cs.cit.tum.de/fileadmin/w00cfj/dis/papers/btrblocks.pdf)
- Vortex (a Rust file format building on BtrBlocks ideas) reports files 38% smaller and 10–25× faster decompression than Parquet+ZSTD on TPC-H SF10, with no general-purpose compression (vendor blog, not peer-reviewed) — [Vortex blog](https://vortex.dev/blog/btrblocks-compressor)
- **FSST** — Boncz, Neumann, Leis, *FSST: Fast Random Access String Compression*, PVLDB 13(11):2649–2661, VLDB 2020 ([PDF](https://www.vldb.org/pvldb/vol13/p2649-boncz.pdf), code [cwida/fsst](https://github.com/cwida/fsst)). A static table of up to 255 symbols (1–8 bytes) maps to 1-byte codes; because the table is static, any single string decompresses independently (random access) — [PDF](https://www.vldb.org/pvldb/vol13/p2649-boncz.pdf)
- FSST measured on the "dbtext" corpus: compression factor 1.63× (wiki) to 3.84× (c_name), average 2.28× in file mode, 2.19× in line mode; LZ4 averages 1.70×. Examples: uuid 1.55× (LZ4) vs 2.44× (FSST); urls2 1.75× vs 2.05× — [PDF](https://www.vldb.org/pvldb/vol13/p2649-boncz.pdf)
- FSST decompresses at ~1–3 GB/s per core; the symbol table is learned from a sample of a few tens of KB — [PDF](https://www.vldb.org/pvldb/vol13/p2649-boncz.pdf)
- **Compressed string dictionaries** — Martínez-Prieto, Brisaboa, Cánovas, Claude, Navarro, *Practical Compressed String Dictionaries*, Information Systems 56 (2016) 73–108 ([PDF](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)): compressed dictionaries can use as little as 5% of original size with lookups in a few microseconds; front coding with Hu-Tucker and Re-Pair variants give the best time/space trade-offs; supports prefix and substring search; C++ library libCSD — [abstract](https://users.dcc.uchile.cl/~gnavarro/abstracts/is15.2.html)

### Inferences
- **Concrete layout for fdindex ("fact chunk").** One BLOB per `(blob_id, lang, parser_ver)`, laid out as columns: `kind[]` (RLE/dictionary), `name_id[]` and `qual_id[]` (per-repo intern ids, then FOR + bit-packing at the chunk's max bit width), `line[]` (references are emitted in source order, so delta-encode then bit-pack: most deltas fit 4–6 bits instead of a 1–3-byte SQLite integer plus per-cell header). For a ~2,900-file repo, a blob with ~200 references would shrink from ~200 rows × (row header + rowid + 3–4 columns, plus a name-index entry repeating the name) to a few hundred bytes. This is the columnar refinement of the earlier report's "varint BLOB" item: varints are per-value; FOR/bit-packing per column is typically tighter and decodes with SIMD. Rust options: `bitpacking` crate (SIMD-BP128), `fastpfor` bindings, or Vortex's encodings — crate maturity not verified here.
- BtrBlocks' result that zstd still beats lightweight schemes on strings (17.13× vs 11.32× on PBI) suggests: intern names first (dictionary encoding is the biggest string win), then apply zstd (dictionary-trained) only over the interned-name table, and keep fact chunks lightweight so per-blob reads stay cheap.
- FSST is the right tool for strings that must stay individually addressable (the intern table itself, paths, signatures) because it keeps random access; expected ~2× on those bytes per the dbtext average. Identifier-like data (uuid/url-like) got 2.0–2.4×.
- Sampling-based selection is cheap to borrow: per chunk, try {plain, FOR+bitpack, delta+bitpack, RLE} on the actual column and keep the smallest — a few dozen lines of Rust.

### Gaps
- Abadi, Madden, Ferreira, *Integrating Compression and Execution in Column-Oriented Database Systems* (SIGMOD 2006) was not fetched in this pass; its classic results (operating directly on RLE/dictionary data) are background knowledge only and are not cited with numbers here.
- ALP (Afroozeh, Kuffó, Boncz, SIGMOD 2024) targets floating-point columns; fdindex facts have no doubles, so it is irrelevant and was not researched.
- No measurement exists of the row-vs-columnar ratio on fdindex's reference table; the 3–6× estimate is extrapolated from BtrBlocks' integer results and SQLite's per-row overhead, and must be checked with `dbstat`.
- Whether a mature Rust FSST crate exists (e.g. `fsst-rs` used by Vortex) was not verified.

## Compression of source-code-derived data (ASTs, program facts, call graphs, Datalog)

### Takeaway
I found little peer-reviewed work that compresses *persisted program-fact stores* specifically. The closest strong evidence is (a) Software Heritage's compressed history graph at ~4.9 bits per arc, and (b) Soufflé's specialized in-memory relation structures (Brie trie, specialized B-tree), which target dense integer tuples. Both reinforce the earlier report's direction: integer-id facts, sorted and compressed, not strings.

### Cited Findings
- Boldi, Pietri, Vigna, Zacchiroli, *Ultra-Large-Scale Repository Analysis via Graph Compression*, SANER 2020, pp. 184–194 ([PDF](https://upsilon.cc/zack/research/publications/saner-2020-swh-graph.pdf)): the whole Software Heritage development-history graph (commits, trees, blobs as a Merkle DAG) compressed with WebGraph at about 4.9 bits per arc, loaded in ~94 GiB RAM, vs 8 bytes per arc uncompressed; edge lookups close to memory random-access time — [PDF](https://upsilon.cc/zack/research/publications/saner-2020-swh-graph.pdf); compression pipeline described at [swh-graph docs](https://docs.softwareheritage.org/devel/swh-graph/compression.html)
- Jordan, Subotić, Zhao, Scholz, *Brie: A Specialized Trie for Concurrent Datalog*, PMAM@PPoPP 2019, pp. 31–40, and *A Specialized B-tree for Concurrent Datalog Evaluation*, PPoPP 2019, pp. 327–339; journal version *Specializing Parallel Data Structures for Datalog*, Concurrency and Computation: Practice and Experience 34(2), 2022 — [dblp](https://dblp.org/pid/124/8970), [PPoPP page](https://ppopp19.sigplan.org/details/PPoPP-2019-papers/30/A-Specialized-B-Tree-for-Concurrent-Datalog-Evaluation)
- Soufflé lets users pick a concurrent B-tree, Brie, or EqRel per relation; Brie handles dense data efficiently thanks to its binary encoding — [FlowLog arXiv 2511.00865](https://arxiv.org/html/2511.00865v3)
- In-memory Datalog engines such as Soufflé incur significant memory usage when scaling to large analyses — [FlowLog arXiv 2511.00865](https://arxiv.org/html/2511.00865v3)

### Inferences
- Brie's lesson for fdindex: a relation of fixed-width integer tuples sorted lexicographically (e.g. `(name_id, blob_ord, line)`) is a trie whose upper levels are shared — exactly what prefix/delta compression of a sorted postings list exploits. A persisted `name_id → [blob_ord]` postings table (delta + bit-packed, or Roaring) replaces the SQLite secondary index on reference names and serves the "by symbol name" read path.
- Software Heritage shows git's Merkle DAG itself compresses to a few bits per edge when nodes get locality-ordered integer ids — supporting storing tree maps as git tree objects by tree id (already covered) with integer ids rather than hashes inside the DB.

### Gaps
- I found no peer-reviewed measurements of CodeQL database size reduction techniques, Kythe/Glean storage compression, or AST compression applied to index stores within the tool budget. AST compression literature (e.g. Franz & Kistler "slim binaries", Evans's grammar-based code compression) targets shipping code, not fact stores, and was not researched.
- Brie's exact memory numbers vs B-tree were not obtained (paper text not fetched).

## Deduplication for versioned data (CDC, delta compression of similar records, version-aware stores)

### Takeaway
Generic dedup systems spend most of their effort finding *which* old record a new record resembles (super-features, Finesse, Odess) and then delta-compress against it. fdindex gets resemblance for free: a blob edited at path P in commit C has a known predecessor blob at P in the parent commit. That makes "delta facts against the predecessor blob" the cheapest high-payoff dedup step. Content-defined chunking and Merkle-DAG version stores (ForkBase, Decibel) mainly help large per-version structures, which for fdindex means tree maps and graphs, not per-blob facts.

### Cited Findings
- Zhang et al., *Finesse: Fine-Grained Feature Locality based Fast Resemblance Detection for Post-Deduplication Delta Compression*, USENIX FAST 2019 ([PDF](https://ranger.uta.edu/~jiang/publication/Conferences/2019/2019-FAST-Finesse.pdf)): splits chunks into fixed sub-chunks and groups their features; speeds up similarity computation 3.2–3.5× over N-transform super-features — [PDF](https://ranger.uta.edu/~jiang/publication/Conferences/2019/2019-FAST-Finesse.pdf), [slides](https://usenix.org/sites/default/files/conference/protected-files/fast19_slides_zhang_yucheng.pdf)
- Odess (ACM TOS 2023) reports ~7.9× faster resemblance detection than Finesse; a 2021 arXiv paper argues Finesse degrades under different chunk sizes and that chunk context matters for resemblance — [arXiv 2106.01273](https://arxiv.org/pdf/2106.01273)
- Xia et al., *FastCDC: A Fast and Efficient Content-Defined Chunking Approach for Data Deduplication*, USENIX ATC 2016, pp. 101–114 ([USENIX](https://www.usenix.org/conference/atc16/technical-sessions/presentation/xia), [PDF](https://ranger.uta.edu/~jiang/publication/Conferences/2016/2016-USENIX-ATC-FastCDC-%20Design%20of%20a%20Fast%20and%20Efficient%20Content-Defined%20Chunking%20Approach%20for%20Data%20Deduplication.pdf)): Gear-hash CDC with cut-point skipping and normalized chunking; cut-point skipping alone loses up to ~15% dedup ratio, normalized chunking restores Rabin-level ratio. The TPDS 2020 extension reports 3–12× faster chunking than prior CDC and 1.2–3.0× system throughput in Destor — [HIT record](https://scholar.hit.edu.cn/en/publications/the-design-of-fast-content-defined-chunking-for-data-deduplicatio/)
- Wang et al., *ForkBase: An Efficient Storage Engine for Blockchain and Forkable Applications*, PVLDB 11(10), VLDB 2018 ([arXiv](https://arxiv.org/pdf/1802.04949)): the POS-tree (Pattern-Oriented-Split tree) combines content-defined node boundaries, Merkle hashing and a B+-tree, so identical content yields identical nodes and pages dedup across versions/branches; supports fast diff and merge — [arXiv](https://arxiv.org/pdf/1802.04949), [Morning Paper summary](https://blog.acolyer.org/2018/06/01/forkbase-an-efficient-storage-engine-for-blockchain-and-forkable-applications/)
- The POS-tree is reported as poorly suited to data made of repeated items, because nodes tend to hit the maximum chunk size — [ForkBase TOS-era arXiv 2004.07585](https://arxiv.org/pdf/2004.07585)
- Maddox et al., *Decibel: The Relational Dataset Branching System*, PVLDB 9(9):624–635, VLDB 2016 ([PubMed record](https://pubmed.ncbi.nlm.nih.gov/28149668/), [DSpace@MIT](https://dspace.mit.edu/handle/1721.1/112346)): evaluates three versioned storage designs (tuple-first, version-first, hybrid) for low storage overhead and fast queries, with a versioning benchmark — [PubMed](https://pubmed.ncbi.nlm.nih.gov/28149668/)

### Inferences
- **Predecessor-delta fact chunks (new).** When indexing blob B at path P, look up the blob A at P in the parent commit (already known from tree maps). If A's fact chunk exists, store B as `(base = A, edit script over A's columns)`: deleted symbol ranges, inserted rows, and a line-shift map (edits above a symbol shift every later line by a constant — a single run in a delta-of-delta encoding). A simpler variant: zstd-compress B's chunk using A's chunk as the dictionary/reference prefix, so unchanged runs become back-references. Bound chain length (e.g. keyframe every 8 versions, as git packs do) so a per-blob read decodes at most a few chunks. Since the measured setup has 83 commits of one repo and most commits touch few files, but each touched file gets a full new fact set today, this attacks the per-version duplication that blob content addressing does not.
- Payoff depends on (unmeasured) how much of the ~168 MB is facts for *edited versions* of the same path vs facts for distinct files. Measure: count distinct blobs per path across the 83 commits; if many paths have 2+ blobs, predecessor deltas pay.
- CDC/POS-tree/prolly-tree stores are designed for large ordered maps that change in place — fdindex's per-commit path→blob maps. Git's own tree objects already give structural sharing for that case (covered by the earlier report), so CDC adds complexity without a new benefit unless tree maps get flattened into one big ordered map.
- Decibel's "version-first vs tuple-first" split maps directly onto fdindex's choice for tree maps: version-first = parent-delta chains; tuple-first = one row per (path, blob) with a version bitmap (Suel's two-level design, covered). Decibel's evaluation is the place to read the query-cost trade-off before choosing.

### Gaps
- Decibel's and ForkBase's storage-overhead numbers were not obtained (evaluation sections not fetched).
- OrpheusDB (VLDB 2017, "Bolt-on Versioning for Relational Databases") partitioning results were not found in this pass.
- Dolt/prolly trees: no peer-reviewed source was fetched; omitted from findings.
- No source measured delta compression of *program facts* across file versions; the predecessor-delta payoff is an inference.

## LSM vs B-tree for append-only, content-addressed, read-mostly data; tries and key prefix compression

### Takeaway
Facebook measured an LSM (RocksDB/MyRocks) using ~50% less space than InnoDB's B-tree on production data, from no fixed page fill, tighter compression and key prefix encoding (3–17%) plus a shared compression dictionary (+3%). fdindex's data is immutable and written in bulk, so it can get the LSM benefits (sorted, densely packed, compressed, never-updated blocks) without an LSM's compaction cost — either by `VACUUM`-ed SQLite `WITHOUT ROWID` tables with fewer indexes, or by immutable segment files.

### Cited Findings
- Dong, Callaghan, Galanis, Borthakur, Savor, Stumm, *Optimizing Space Amplification in RocksDB*, CIDR 2017 ([PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)): RocksDB requires roughly 50% less storage space than InnoDB for Facebook's UDB data; techniques include dynamic level sizing, per-level tiered compression, shared compression dictionary, prefix Bloom filters — [PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- Key prefix encoding (not writing the repeated prefix of the previous key) "reduces space requirements by 3% – 17%" — [PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- A shared data dictionary per SST file "can reduce space requirements by an additional 3%"; dictionaries matter most with small blocks — [PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- InnoDB compressed pages have fixed sizes on disk, which wastes space; in LSMs a larger block size improves compression without hurting write amplification, while in B-trees larger blocks degrade both read and write amplification — [PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- One can optimize for any two of space, read and write amplification at the cost of the third (Athanassoulis et al., RUM conjecture, as cited) — [PDF](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- Front-coded compressed string dictionaries reach ~5% of original size with microsecond lookups and prefix search — [Martínez-Prieto et al. 2016](https://users.dcc.uchile.cl/~gnavarro/ps/is15.2.pdf)

### Inferences
- fdindex is the ideal case for the LSM space argument: writes are append-only and immutable, so "compaction" happens once at write time. The cheapest adoption is within SQLite: `WITHOUT ROWID` clustered on the read key (`(blob_id, lang, parser_ver)` for facts), fewer secondary indexes, periodic `VACUUM` to repack pages, and page size 8–16 KB if sqlite-zstd/VFS compression is used (bigger blocks compress better, per the RocksDB finding).
- SQLite B-tree index pages store each key in full (no prefix compression). A secondary index on reference `name` strings duplicates every name once per reference — likely a large share of the 168 MB (verify with `dbstat`). Replacing it with a postings table keyed by `name_id` (one row per name: delta-coded blob ordinals) or the FST proposed earlier removes that duplication.
- Front coding (sorted names, each stored as `(shared_prefix_len, suffix)`, in buckets of 16–64 with the bucket head stored in full) is a simple, Rust-implementable alternative to `fst` for the name dictionary, and keeps binary search at the bucket level. Qualified names (`Module.Type.method`) share long prefixes, so front coding fits them well.
- A full LSM (RocksDB via `rust-rocksdb`) replaces SQLite and gains ~30–50% (by analogy with the measured UDB result) but is high effort and loses SQL; not recommended before the cheaper steps.

### Gaps
- No peer-reviewed measurement of SQLite's B-tree space overhead vs an LSM was found; the analogy uses InnoDB.
- Succinct on-disk tries (e.g. SuRF/Fast Succinct Tries, SIGMOD 2018; marisa-trie) were not researched in this pass beyond what the earlier report's `fst` item covers.
- WiscKey-style key/value separation was not researched; values here are small, so it probably does not apply.

## Trained-dictionary compression for many small similar records

### Takeaway
Trained zstd dictionaries give large ratio gains on small (~1 KB) records and make compression and decompression faster, but the measured *incremental* gain on top of already block-compressed data was small (+3% in RocksDB). For fdindex, a dictionary helps if each blob's facts are compressed independently (small payloads); it helps little if many facts share one large compressed block.

### Cited Findings
- zstd: on a sample of ~10K records of ~1 KB each, "the compression ratio achievable on small data improves dramatically" with a trained dictionary, "while simultaneously providing faster compression and decompression speeds" (figures are in charts only) — [zstd README](https://raw.githubusercontent.com/facebook/zstd/dev/README.md)
- Dictionary gains are mostly effective in the first few KB of an input; training requires correlation among samples, and one dictionary per data type gives the most benefit — [zstd benchmarks page](https://www.mintlify.com/facebook/zstd/resources/benchmarks), [zstd README](https://raw.githubusercontent.com/facebook/zstd/dev/README.md)
- RocksDB: a per-file shared dictionary saved an additional 3% on top of block compression — [CIDR 2017](https://cidrdb.org/cidr2017/papers/p82-dong-cidr17.pdf)
- sqlite-zstd (already covered) measured 74–91% reduction using trained dictionaries on row data — [phiresky blog](https://phiresky.github.io/blog/2022/sqlite-zstd/) (cited in the earlier report)

### Inferences
- Order matters: lightweight columnar encoding (section 1) removes most redundancy that a dictionary would otherwise capture (repeated names, monotone lines). Train dictionaries over the *encoded* chunks, one per language (Swift vs Elm facts differ in kind/qualifier distributions), and re-train when the parser version changes.
- The `zstd` Rust crate exposes dictionary training and `EncoderDictionary`/`DecoderDictionary`; store dictionaries in a `dicts(id, lang, parser_ver, bytes)` table and tag each chunk with its dictionary id.
- Expected incremental gain on top of section 1's encoding: modest (single-digit to ~20%, extrapolated from RocksDB's +3% on top of block compression and zstd's large gains on raw 1 KB records). Low effort, so still worth doing last.

### Gaps
- No published numbers for zstd dictionary gains on records already lightweight-encoded; must be measured on fdindex chunks.
- The exact ratios in zstd's github-users benchmark are only in charts and were not extracted.
