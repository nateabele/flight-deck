# Indexing performance: academic techniques for faster build, incremental update and query in fdindex

Scope: techniques that the earlier report ([Code index research leads](../../reports/Code%20index%20research%20leads.md)) does not cover. That report already covers stack graphs, Zwaan 2022, Glean, SCIP, salsa durability, rustc red-green early cutoff, Build Systems à la Carte, Blackbird, Cox trigrams and Zoekt. This note cites those only where it adds new evidence.

Baseline (from the brief, not re-measured here): cold index of 2,960 files ≈ 1.3 s (parse ≈ 1 s, graph ≈ 0.35 s). Warm queries take 2–25 ms. The first graph build per new commit takes ≈ 0.4 s. **None of the payoffs below has been measured on fdindex.** Every "est." is a projection from the baseline numbers.

Ranked shortlist by payoff/effort (details and sources are in the sections below):

| Rank | Technique (source) | fdindex application | Est. payoff | Effort |
|---|---|---|---|---|
| 1 | Keep file-level invalidation. Do not move to symbol-level dependency tracking (Ekstazi ISSTA 2015; Legunsen FSE 2016) | Keep "changed file + importers" as the unit. Add an export-surface checksum (the earlier report's early cutoff). Exclude package/library nodes from invalidation traversal | Avoids a costly redesign. Method-level was slower than doing nothing in the RTS study | Low (a decision) |
| 2 | Warm-started, frontier-limited PageRank (Dynamic Frontier PageRank, Sahu 2024; Ohsaka KDD 2015) | Seed a new commit's or overlay's PageRank from the parent vector. Iterate only on vertices whose rank moved more than a threshold | A large share of the PageRank part of the 0.35–0.4 s graph build (est.). Its share of the graph build is unknown, so measure it first | Low (1–2 days) |
| 3 | Local push PPR (Andersen–Chung–Lang FOCS 2006; FORA KDD 2017; Zhang–Lofgren–Goel KDD 2016) | Compute task-personalized `map` ranking (the earlier report's action 3) with forward push from the diff files, not with full power iteration. Update it incrementally on overlay edges | Personalized rank in well under 1 ms on a graph of about 3k files / 650k edges (est.). Keeps the earlier PPR proposal cheap per query | Low–medium |
| 4 | Incremental Datalog with deletion support (DRed/DRedL, IncA OOPSLA 2018; Laddder PLDI 2021; incremental Soufflé) | Only if resolution grows into a recursive fixpoint (re-exports, wildcard imports, Swift extensions). Model resolution as Datalog and maintain it with counting/DRed so overlay edits cost ms | Overlay updates stay in the ms range as the rules get recursive. The cost is memory (about 2× in IncA) | High |
| 5 | Embedded Rust Datalog (Ascent, CC 2022) | A prototype path for item 4 without leaving Rust. Ascent is non-incremental, so use it to *express* resolution rules and benchmark them against the hand-written resolver | Clarity and parallelism. No incremental win by itself | Medium |
| 6 | Minimal perfect hashing for frozen name tables (PTHash SIGIR 2021; PtrHash SEA 2025) | Freeze the per-repo name → id table and the qualified-name → symbol table at compaction. Probe them with an MPHF plus a fingerprint check | Small. Resolution lookups are probably not the bottleneck at 650k refs. Worth it only if a profile shows hash probes are hot | Low–medium |
| 7 | Flat/arena AST and fact extraction (fAST, ICSE 2019 poster) | Convert tree-sitter output straight into flat fact arrays (u32 ids, SoA). Do not build an intermediate owned tree | Cuts allocation in the ~1 s parse phase. The size of the win is not established by the literature | Medium |

## Incremental parsing and incremental static analysis at scale

### Takeaway
Incremental Datalog engines (IncA/DRedL, Laddder, incremental Soufflé) show that recursive, whole-program analyses can be kept up to date in milliseconds per edit. They pay for this with large initialization times and memory (about 2× in IncA). fdindex's resolution is mostly non-recursive (imports → files, refs → symbols), so the techniques matter only if resolution grows recursive rules. The cheaper lesson is the deletion-aware maintenance discipline (DRed / support counting). That discipline makes overlay edits safe without global recomputation.

### Cited Findings
- **Szabó, Bergmann, Erdweg, Voelter, "Incrementalizing Lattice-Based Program Analyses in Datalog", PACMPL 2 (OOPSLA 2018), Article 139, DOI 10.1145/3276509.** The paper presents the DRedL algorithm. It extends Delete-and-Rederive (DRed) incremental Datalog maintenance to recursive aggregation over user-defined lattices. It was integrated into the MPS language workbench — [PDF](https://voelter.de/data/pub/inca-oopsla2018.pdf); [Mainz record](https://bibliographie.ub.uni-mainz.de/catalog/publication-67181)
- IncA evaluation: two intra-procedural Java analyses (flow-sensitive strong-update points-to; character-inclusion and prefix-suffix string analyses) were run on four real-world Java projects of up to 70 KLoC. "The initialization takes a few tens of seconds, while an incremental update takes a few milliseconds on average." The flow-sensitive points-to analysis "requires two times the IDE memory usage". The character-inclusion lattice adds about 500 MB over prefix-suffix — [PDF](https://voelter.de/data/pub/inca-oopsla2018.pdf)
- The IncA authors attribute much of the memory overhead to the incremental backend (Viatra Query) breaking rules into many cached intermediate relations — [PDF](https://voelter.de/data/pub/inca-oopsla2018.pdf)
- **Szabó, Erdweg, Bergmann, "Incremental Whole-Program Analysis in Datalog with Lattices", PLDI 2021.** The paper introduces the Laddder solver. Its non-standard aggregation semantics relax monotonicity requirements. Laddder "responds to virtually all code changes within 10 ms" on real-world Java points-to, constant-propagation and interval analyses, where the previous solver needed tens of seconds. Earlier Datalog frameworks were only incremental-fast on *intra*-procedural analyses — [PDF](https://www.pl.informatik.uni-mainz.de/files/2021/04/inca-whole-program.pdf); [PLDI page](https://pldi21.sigplan.org/details/pldi-2021-papers/1/Incremental-Whole-Program-Analysis-in-Datalog-with-Lattices); [KIT record](https://publikationen.bibliothek.kit.edu/1000188601)
- **Incremental Soufflé** (Zhao, Subotić, Scholz, SAPLING 2019). This is a counting-based incremental strategy for recursive Datalog that keeps a count per iteration. It was implemented in Soufflé with only preliminary results — [abstract](https://comp.anu.edu.au/sapling/2019/abstracts/zhao-abstract.pdf)
- Zhao, Subotić, Raghothaman, Scholz (arXiv 2501.09225) built incremental provenance on incremental Soufflé. They evaluated it on DaCapo with Doop and report a speedup of over 26.9× against state-of-the-art techniques for their rollback task — [arXiv](https://arxiv.org/pdf/2501.09225)
- A DBSP-based incremental Datalog reported up to about 2× over Soufflé's recompute-from-scratch for incremental updates. The source is a workshop paper — [CEUR-WS Vol-3801](https://ceur-ws.org/Vol-3801/paper1.pdf)
- **Sahebolamri, Gilray, Micinski, "Seamless Deductive Inference via Macros" (Ascent), CC 2022, DOI 10.1145/3497776.3517779.** Datalog is embedded in Rust via proc macros and compiles to semi-naive evaluation. It reports performance comparable to Datafrog and Soufflé, and about two orders of magnitude faster than Flix on the Rust borrow checker and other benchmarks. It is *not* incremental — [CC 2022 page](https://conf.researchr.org/details/CC-2022/CC-2022-research-papers/8/Seamless-Deductive-Inference-via-Macros); [Formulog paper describing Ascent](https://arxiv.org/html/2408.14017v3)
- Incremental call-graph construction for IDEs: the literature found is old (Souter & Pollock ICSM 2001, an Eclipse tech report from 2009). It reports "significant time savings" without ms-level numbers — [Waterloo TR CS-2009-07](https://cs.uwaterloo.ca/research/tr/2009/CS-2009-07.pdf); [Souter & Pollock](https://sites.udel.edu/se-research/2001/11/08/call-graph-reanalysis-for-object-oriented-software-maintenance/). Feldthaus et al., ICSE 2013, build approximate field-based JS call graphs for IDEs. The analysis is scalable but unsound in principle, and it is not incremental — [ICSE 2013](https://2013.icse-conferences.org/content/efficient-construction-approximate-call-graphs-javascript-ide-services.html)

### Inferences
- fdindex's overlay rule ("re-resolve changed files and importers") is a hand-rolled, non-recursive version of what DRed does. DRed's main contribution for fdindex is a correctness discipline: on delete, retract every derived fact that had the deleted fact as support, then re-derive the facts that have alternative support. This applies to the **unique-name fallback**, a global aggregate ("exactly one symbol with this name"). Adding a second definition anywhere must retract fallback edges repo-wide. Support counts per name (count of definitions per name id) make that O(affected refs), not a rescan.
- IncA/Laddder numbers (ms updates, tens-of-seconds init, about 2× memory) come from analyses far heavier than fdindex's resolver, which already rebuilds a whole graph in about 0.35 s. Adopting a general incremental Datalog engine would probably *raise* fdindex's memory (already the binding constraint per the earlier report) and buy little latency. Rank: only if recursive rules arrive (TS `export * from`, Elixir `use` macro expansion, Swift extensions across modules).
- Ascent is the lowest-risk way to *prototype* resolution as declarative rules in Rust. It would let fdindex test whether a rule set is monotone before committing to an incremental engine.
- No recent (2020–2026) peer-reviewed incremental parsing paper with measured throughput turned up. Tree-sitter's incremental reparse already implements the classic approach. fdindex keys facts by blob id, so it re-parses whole files on change anyway. That is the right call, because files are small and the per-file parse cost (about 0.34 ms per file on average: 1 s / 2,960) is below most other overheads.

### Gaps
- I did not extract per-benchmark tables from the Laddder PDF (only the headline "within 10 ms" vs "tens of seconds"). Its memory numbers are unknown here.
- I found no peer-reviewed study of differential dataflow / DDlog applied to program analysis with measured latencies.
- I found no 2020–2026 paper on incremental call-graph construction with ms-level evaluation.

## Parallel graph construction and incremental PageRank / personalized PageRank

### Takeaway
The literature is consistent on one point: after a small change, do not recompute PageRank from scratch. Warm-start from the previous vector and propagate only from affected vertices (Dynamic Frontier). For personalized PageRank, use local push, which costs time proportional to 1/ε and not to graph size, and update it incrementally on edge changes (Zhang–Lofgren–Goel). Both fit fdindex directly. The per-commit graph build reuses the parent's PageRank vector, and the task-personalized `map` from the earlier report becomes a sub-millisecond push.

### Cited Findings
- **Andersen, Chung, Lang, "Local Graph Partitioning using PageRank Vectors", FOCS 2006** is the origin of forward push. Approximate PPR is computed by pushing residual mass locally, with work bounded independent of graph size. The bound and invariant are restated in the next item. (I did not fetch the original paper. Its algorithm is described in the Zhang et al. paper below.)
- **Zhang, Lofgren, Goel, "Approximate Personalized PageRank on Dynamic Graphs", KDD 2016, DOI 10.1145/2939672.2939804.** The paper gives dynamic Forward Push and Reverse Push algorithms that maintain an (estimate, residual) pair under the invariant π(s,t) = P(s,t) + Σₓ R(s,x)·π(x,t). On an edge insert or delete at u, only u's residual is corrected (because its out-degree changes). Then a local push restores |residual|/degree ≤ ε. For Forward Push on undirected graphs with a random source, the total cost over k updates is O(k + 1/ε). Measured: their forward-push update is 1.5–3.5× faster than Ohsaka et al. For top-K PPR it uses 4.5–12× less storage than Bahmani et al.'s Monte Carlo, and its edge updates are 1.5–2.5× faster — [arXiv/ar5iv](https://ar5iv.labs.arxiv.org/html/1603.07796); [PDF](https://arxiv.org/pdf/1603.07796)
- **Bahmani, Chowdhury, Goel, "Fast Incremental and Personalized PageRank", VLDB 2011 (PVLDB 4(3)).** Monte Carlo PageRank keeps stored random-walk segments per node. Keeping all estimates accurate over m random-order edge arrivals costs O(n ln m / ε²) total work, and deletions are handled similarly — [arXiv](https://arxiv.org/pdf/1006.2880). Lofgren shows that the random-order assumption is necessary, because adversarial orders force many walk updates — [arXiv 1204.5500](https://arxiv.org/pdf/1204.5500)
- **Ohsaka, Maehara, Kawarabayashi, "Efficient PageRank Tracking in Evolving Networks", KDD 2015, DOI 10.1145/2783258.2783297** is the push-based PageRank tracking baseline that Zhang et al. improve on — [Springer record](https://www.springerprofessional.de/doi/10.1145/2783258.2783297)
- **Wang, Yang, Xiao, Wei, Yang, "FORA: Simple and Effective Approximate Single-Source Personalized PageRank", KDD 2017** combines Forward Push (fast, no guarantee) with Monte Carlo walks from the remaining residuals (accurate). It answers a top-500 SSPPR query within 5 s on billion-edge Twitter (conference version) and within 1 s in the TODS 2019 version, on one commodity server — [TR PDF](https://www1.se.cuhk.edu.hk/~swang/foratr.pdf); [TODS/arXiv 1908.10583](https://arxiv.org/pdf/1908.10583). SpeedPPR (2021) claims up to an order of magnitude over FORA — [arXiv 2101.03652](https://www.arxiv.org/pdf/2101.03652)
- **Sahu et al., Dynamic Frontier (DF / DF-P) PageRank, arXiv 2024 (author technical reports, not peer-reviewed as found).** Affected vertices are marked incrementally as rank changes propagate past a tolerance (DF-P adds pruning). On a 64-core EPYC-7742, DF beat static PageRank by 7.8×, naive-dynamic (warm start over all vertices) by 2.9× and Dynamic Traversal by 3.9× at batch size 10⁻⁷|E|. Improved DF/DF-P beat static by 5.2×/15.2× on real dynamic graphs. A GPU port reports only 2.1–3.1× over static — [arXiv 2401.03256](https://arxiv.org/abs/2401.03256v2); [arXiv 2401.15870](https://arxiv.org/abs/2401.15870v2); [GPU arXiv 2404.08299](https://arxiv.org/html/2404.08299v2)
- Later dynamic-PPR work (SIGMOD 2023) notes that index-based dynamic PPR solutions (stored walks) have prohibitive index-maintenance cost — [ar5iv 2212.10288](https://ar5iv.labs.arxiv.org/html/2212.10288)

### Inferences
- **Per-commit graph (≈0.4 s first build):** start power iteration from the cached PageRank vector of the nearest cached ancestor commit, remapped by file id. Then run DF-style iteration that only processes vertices whose in-neighbors changed by more than τ. The "naive-dynamic" warm start alone is the cheap first step: a few lines of code. DF adds frontier marking. Expected: PageRank iterations drop from tens to a few (est.). The PageRank share of the 0.35 s graph build is not given in the brief, so profile it before claiming the win.
- **Overlay edits:** with forward push maintained per active task seed (diff files), an overlay edit that changes k edges costs O(k) plus a local re-push (Zhang et al.). That replaces "recompute PageRank after re-resolution". At about 3k nodes, even a full push with ε ≈ 1e-4 touches at most ~10⁴ residual updates. That is sub-millisecond in Rust (est.).
- Monte Carlo / stored-walk methods (Bahmani, FORA's walk phase) are a poor fit. They need walk indexes that add memory, which is fdindex's binding constraint, and the graphs are small enough that deterministic push converges fast.
- Parallelism matters little at this graph size. The DF speedups were measured on billion-edge graphs with 64 cores. On a graph of about 3k nodes / 650k edges, a single-threaded CSR push or iteration is cache-resident. CSR is the earlier report's action, and it is the prerequisite.

### Gaps
- I found no measurement of incremental PageRank on *code* dependency graphs, which are small and dense per node. All results come from web/social graphs.
- The DF PageRank papers are author technical reports (arXiv). I did not confirm peer-reviewed venues for them.
- I did not fetch Andersen–Chung–Lang directly.

## Fast symbol/name lookup structures

### Takeaway
Minimal perfect hashing (PTHash, PtrHash) gives compact, fast lookups over *static* key sets: 2–4× faster lookups than earlier MPHFs at similar space, and about 8–12 ns/key in PtrHash. This fits frozen name tables built at compaction. The literature does not suggest that name lookup is fdindex's bottleneck. Profile before adopting it.

### Cited Findings
- **Pibiri & Trani, "PTHash: Revisiting FCH Minimal Perfect Hashing", SIGIR 2021** uses about the same space as prior state-of-the-art MPHFs with 2–4× better lookup time. The TKDE 2023 extension reports 2–6× better lookup on large string collections — [arXiv 2104.10402](https://arxiv.org/pdf/2104.10402); [code](https://github.com/hmusta/pthash)
- **PtrHash (Groot Koerkamp, SEA 2025)** trades some memory for query speed: as low as 12 ns/key when looping over queries and 8 ns/key when streaming — [LIPIcs SEA 2025](https://drops.dagstuhl.de/storage/00lipics/lipics-vol338-sea2025/html/LIPIcs.SEA.2025.21/LIPIcs.SEA.2025.21.html); [arXiv 2502.15539](https://arxiv.org/html/2502.15539v2)

### Inferences
- An MPHF maps a *known* key set to [0, n) with no stored keys. For a string → id interner, keep a fingerprint or the string offset to reject unknown names (refs to names that have no definition are common: 48% of refs were unresolved per the earlier report). Rust ports exist (`ptr_hash`), but I did not verify their maturity.
- Use case: a frozen per-repo name table (built at compaction, persisted next to SQLite, mmap'd) plus a small mutable delta interner for new names. This mirrors the earlier report's FST suggestion, but optimized for exact lookup and not prefix search. Payoff at 650k refs: if each lookup today is a SipHash `HashMap<String,_>` probe (~30–60 ns, est.), MPHF + FxHash saves roughly 20–40 ms per full resolution at most (est.). That is a small share of 0.35 s. Rank: low priority unless a profile shows hashing above ~10% of graph build.
- Learned indexes and cache-conscious hash tables: I found no evidence that they beat a good open-addressing table (hashbrown / SwissTable, already Rust's default `HashMap`) at this scale. The cheapest step is switching the hasher (SipHash → FxHash/ahash) for interned integer keys. That is engineering folklore, not a cited paper.

### Gaps
- I did not search for or fetch learned-index papers (Kraska et al. SIGMOD 2018). I judged them irrelevant for a ~10⁵-key in-memory table, but no source backs that judgment.
- I found no peer-reviewed study comparing hash table designs for symbol tables in compilers or indexers.

## Data-oriented design and cache efficiency for AST/fact extraction

### Takeaway
The peer-reviewed evidence is thin. The main academic item is an ICSE 2019 poster on flattened ASTs (offset-based arrays), and its 100× figure is about *loading serialized ASTs*, not parsing. The practical lever for fdindex is avoiding intermediate allocations between tree-sitter's tree and the fact rows. The size of that win has to be measured, not cited.

### Cited Findings
- **"fAST: Flattening Abstract Syntax Trees for Efficiency", ICSE 2019 poster** stores an AST as a flat 1-D array with pointers replaced by integer offsets. It reports that loading the flattened AST is about 100× faster than loading a textual AST form, over 30 open-source projects in 7 languages. This is a load/deserialize comparison, not source parsing — [ICSE 2019 poster](https://2019.icse-conferences.org/details/icse-2019-Posters/24/fAST-Flattening-Abstract-Syntax-Trees-for-Efficiency)
- A PEG AST-construction study (arXiv 1507.08610) measures AST construction costs for C, XML and C# in ms, without a data-oriented comparison — [arXiv](https://arxiv.org/pdf/1507.08610)

### Inferences
- In fdindex, parse is about 1 s of the 1.3 s cold build (about 0.34 ms per file). The levers, in order of likely payoff (all est., unmeasured):
  1. **Parallelism over files.** If it is not already parallel, a rayon pool over 2,960 independent files should cut 1 s to about 1 s / cores. This is the obvious first check.
  2. **Reuse one tree-sitter `Parser` and `QueryCursor` per thread**, and compile queries once.
  3. **Emit facts into flat per-file SoA buffers** (u32 name ids, byte ranges) and write one packed BLOB row per blob. This overlaps with the earlier report's fact-packing idea and avoids per-fact `String` allocations and per-row SQLite inserts.
  4. **Batch SQLite writes** in one transaction per N blobs with prepared statements.
- The fAST result supports the earlier report's "pack facts into one BLOB per blob" direction for *reload* speed: reading flat arrays beats rebuilding object graphs. It does not quantify parse-side gains.

### Gaps
- I found no peer-reviewed measurement of tree-sitter parse throughput or of data-oriented AST layouts in production compilers (Zig and Carbon flat ASTs are documented in talks and design docs, which I did not find via search here).
- I do not know whether fdindex already parallelizes parsing. The brief does not say.

## Change impact analysis algorithms that are incremental (regression test selection)

### Takeaway
The RTS literature gives the clearest measured evidence on *granularity*. File/class-level dependency tracking beats method-level, because finer granularity costs more analysis than it saves. Method-level static RTS was slower than running everything. Excluding libraries from the dependency analysis cut analysis overhead about 5× in one project. Both results support keeping fdindex's file-level "changed + importers" invalidation, adding a content checksum for early cutoff, and treating packages as opaque.

### Cited Findings
- **Gligoric, Eloussi, Marinov, "Practical Regression Test Selection with Dynamic File Dependencies", ISSTA 2015, DOI 10.1145/2771783.2771784** (ACM SIGSOFT Distinguished Paper). Ekstazi tracks dynamic dependencies of each test class at *file* (class-file) granularity, using checksums over bytecode. It was evaluated on 615 revisions of 32 projects (about 5M LOC). Testing time dropped by 32% on average, and by 54% for longer-running suites — [abstract](https://users.ece.utexas.edu/~gligoric/papers/abstracts/GligoricETAL15Ekstazi.txt); [Gligoric PhD thesis](https://users.ece.utexas.edu/~gligoric/papers/Gligoric15PhD.pdf)
- Ekstazi's own evaluation found that class-level granularity gives better results than method-level granularity — [Legunsen et al. FSE 2016 abstract](https://mir.cs.illinois.edu/~marinov/publications/LegunsenETAL16StaticRTS.pdf)
- **Legunsen, Hariri, Shi, Lu, Zhang, Marinov, "An Extensive Study of Static Regression Test Selection in Modern Software Evolution", FSE 2016** (the basis of the STARTS tool). The study covers 985 revisions of 22 projects. Ekstazi, class-level static RTS and method-level static RTS selected 20.6%, 29.4% and 43.8% of tests. Class-level static and Ekstazi took 62.5–68.2% of RetestAll end-to-end time. Method-level static RTS was "substantially slower ... even worse than RetestAll" ("effectively useless"). Safety violations occurred in 0.2% of revisions for class-level and 10.6% for method-level — [PDF](https://mir.cs.illinois.edu/~marinov/publications/LegunsenETAL16StaticRTS.pdf)
- Same study: without library exclusion, CHA call-graph analysis overhead on commons-math was 2527.9% of RetestAll, against 527.3% with library exclusion, because 33,770 classes had to be analyzed. The more precise RTA selected the same tests as CHA wherever neither timed out — [PDF](https://mir.cs.illinois.edu/~marinov/publications/LegunsenETAL16StaticRTS.pdf)
- RTS gave no benefit for suites under about 5 s. Ekstazi was worse than RetestAll on 5 projects, all with tests under 5 s — [PDF](https://mir.cs.illinois.edu/~marinov/publications/LegunsenETAL16StaticRTS.pdf)
- Shin & Ghosh found that STARTS (static) over-estimates dependencies and selects more tests than dynamic Ekstazi and HyRTS — [Colorado State record](https://mountainscholar.org/items/a24459b0-e957-43e2-b1d5-1ed8a5ff79d6/full)
- Ekstazi# (.NET) cut executed test methods by 75.61% and test time by 65.26%, beyond module-level selection — [Vasic et al. 2017](https://users.ece.utexas.edu/~gligoric/papers/VasicETAL17EkstaziSharp.pdf)

### Inferences
- **Granularity decision (rank 1):** fdindex's overlay re-resolution is the same problem as RTS: which derived results does a change invalidate? The measured evidence says file-level tracking plus a content checksum is the sweet spot, and per-symbol dependency graphs cost more than they save. That argues against Zwaan-style per-name dependency tracking unless measured overlay work shows importer fan-out dominates. A per-file export-surface hash (the earlier report's action 9) is Ekstazi's "smart checksum" idea applied to resolution. This adds measured support to that proposal.
- **Library exclusion corresponds to package views:** the 2527.9% → 527.3% result is direct evidence that dependency traversal must stop at library boundaries. In fdindex, Elm/npm/cargo package views should be leaves in importer traversal and in invalidation, never re-walked on overlay edits.
- **Threshold effect:** RTS does not pay below about 5 s of test time. Similarly, at about 0.35 s for a full graph build, incremental re-resolution pays only if its bookkeeping is cheap. When an overlay touches more than a handful of high-fan-in files, falling back to a full rebuild may be faster. A simple heuristic: if importers > X% of files, rebuild. Measure X.
- **Tests as an fdindex feature:** `impact` can offer class/file-level static test selection (STARTS-style: the transitive importers of changed files that are test files). The FSE 2016 data says this is about as effective as dynamic tracking at 0.2% unsafe revisions.

### Gaps
- I found no source that measures Ekstazi's dependency-collection overhead separately from test execution in a form comparable to fdindex's resolution cost.
- No RTS study targets Elm, Swift, Elixir or TypeScript. All the cited numbers are Java/.NET.
