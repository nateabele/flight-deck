# Fast full-text and regex code search indexes for fdindex

Scope: indexed substring/regex search over source code that a machine-wide Rust daemon (fdindex) can adopt. fdindex context: content addressed by git blob id, worktree = base tree + overlay, e.g. 85 worktrees of one ~2,900-file repo on 83 commits sharing most blobs; `grep search_bodies` scans function bodies on demand (~42 ms); facts in SQLite per repo. Research date: 2026-11-01. Around 15 tool calls; no live measurements on fdindex were taken (this is literature research, so every fdindex number below is an estimate, labeled as an inference).

Ranked shortlist (payoff/effort, low-hanging first; the reasoning is in the Inferences sections):
1. **Dedup-scan before indexing**: run the regex once per *unique blob* in the query scope and fan the hits out to the worktrees that contain each blob. No index, just Blackbird's dedup idea. Effort: days. Payoff: up to ~85x less scanning for "all worktrees" queries.
2. **Blob-keyed trigram index (Cox / codesearch design)** over unique blobs, with a regex-to-trigram planner built on the `regex-syntax` HIR and Roaring/varint postings over blob ordinals. A worktree query = postings ∩ the worktree's blob bitmap, plus a direct scan of the overlay files. Effort: ~1–2 weeks. Index ~20% of unique-content size.
3. **Overlay handling the Cursor/syntext way**: the immutable base index is pinned to a commit, and dirty files go in a small in-memory overlay (or are just scanned). No shard rebuild on edit.
4. **Selectivity upgrades only if measured false positives demand them**: Cursor's 2-byte locMask/nextMask per posting, or sparse n-grams (GitHub/Cursor/ClickHouse). Positional trigrams (Zoekt, ~3x corpus) and suffix arrays (livegrep) are not worth it at this scale.
5. **Tantivy: not recommended** for regex/substring. Its RegexQuery matches individual terms, so a custom trigram index is the better fit.

## 1. Trigram indexes (Cox / Google Code Search, Zoekt, Blackbird, Cursor, Hound/livegrep)

### Takeaway
A trigram inverted index plus a regex-to-boolean-trigram-query planner plus full-regex verification of the candidates is the proven baseline. It costs about 20% of the corpus on disk and gives 10–100x over brute force (Cox, 2012). Every major successor (Zoekt, Blackbird, Cursor) is a refinement of trigram selectivity or of deduplication.

### Cited Findings
- **Russ Cox, "Regular Expression Matching with a Trigram Index, or How Google Code Search Worked", swtch.com, January 2012** — [swtch.com/~rsc/regexp/regexp4.html](https://swtch.com/~rsc/regexp/regexp4.html)
  - Core idea: an inverted index maps each trigram to the documents that contain it. A regex is turned into an AND/OR trigram query, and only the candidate documents are scanned with the real regex. Trigrams were chosen because there are "too few distinct 2-grams and too many distinct 4-grams." — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
  - Query translation computes, per regex node, `emptyable`, `exact` (the set of strings, or unknown), `prefix`, `suffix` and `match` (the trigram query). Concatenation takes the cross product of exact sets, alternation takes unions and ORs, and `e*` makes exact unknown. Strings under 3 chars give ANY. Example: `ab[cd]e` → `(abc AND bce) OR (abd AND bde)`. — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
  - Size: Linux 3.1.3 (420 MB) → 77 MB index (~20% of corpus). — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
  - Latency: `hello world` in Linux 3.1.3: 36,972 files narrowed to 25 candidates, 0.01 s vs 1.96 s brute force. Case-insensitive: 599 candidates, 0.08 s vs 1.59 s. `DATAKIT` in /usr/include: 2,739 → 3 files, 0.00 s vs 0.11 s. — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
  - `csearch` mmaps the index (no server process needed). The indexer skips invalid UTF-8, very long lines, and files with very many distinct trigrams. — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
- **Zoekt design doc (Sourcegraph, originally Google; doc/design.md, undated, maintained)** — [github.com/sourcegraph/zoekt/blob/main/doc/design.md](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
  - Positional trigrams store each occurrence's offset. A query checks two trigrams (the rarest pair, e.g. "qui" over "the") at the right distance. Regex: extract literals into AND/OR, then verify. — [Zoekt design](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
  - Branches: each file blob carries a **bitmask of the branches** it appears in (master=1, staging=2, stable=4). Identical content in several branches is stored once, so many similar branches can be indexed "with little space overhead." — [Zoekt design](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
  - Size: positional index ≈ 3x corpus (2x offsets + 1x content), shard ≈ 3.5x corpus. Search needs ~1.2x corpus in RAM. Shards are single mmap-friendly files with uint32 offsets (<4 GB shard, ~1 GB content). One goroutine per shard. — [Zoekt design](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
  - Latency: only a goal is stated ("sub-50ms results on large codebases, such as Android (~2G text) or Chrome"); no measured figure. — [Zoekt design](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
- **Ryan Hitchman, "A 5x reduction in RAM usage with Zoekt memory optimizations", Sourcegraph blog, 2021-08-19** — [sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)
  - Test corpus: 19,000 repos, 2.6 B lines, 166 GB. Live heap went from 22 GB to 4 GB (1,400 KB → 310 KB per repo) "with no measurable latency changes." — [Sourcegraph 2021](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)
  - The biggest win: replacing a Go map from trigram to postings offset (~40 B/entry) with sorted arrays plus binary search, 15 GB → 5 GB. Splitting 64-bit ngrams into 32-bit halves → 3.5 GB. Separate ASCII/Unicode trigrams → 2.3 GB. Keeping filename postings compressed → 3.3 GB to 1.1 GB. Sparse rune-offset tables → 2.3 GB to 0.2 GB. — [Sourcegraph 2021](https://sourcegraph.com/blog/zoekt-memory-optimizations-for-sourcegraph-cloud)
- **Timothy Clem (GitHub), "The technology behind GitHub's new code search", GitHub Engineering blog, 2023-02-06** — [github.blog/…/the-technology-behind-githubs-new-code-search](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
  - Blackbird is a custom Rust engine. ripgrep does ~0.6 GB/s/core (13 GB in 2.769 s), so brute force over 115 TB would take 2,048 cores for 96 s per query. — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
  - Trigrams were "not selective" for common sequences like `for`, and follow-masks "saturated too quickly". They moved to **sparse grams** (see §2). — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
  - Shards are keyed by **git blob SHA**, which gives even spread and no duplication. Dedup plus delta indexing cut 115 TB to ~28 TB of unique content. The index is 25 TB including a compressed copy of the content (~¼ of the original). — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
  - Posting lists are read through lazy sorted-doc-id iterators (AND = intersect, OR = union) that stop early once enough results exist. Compaction re-sorts doc ids by score. The candidates are re-verified against the content. — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
  - Perf: ingest ~120,000 docs/s. Shard p99 "on the order of 100 ms" and ~1 core·100 ms per query. Beta corpus: 45 M repos, 115 TB, 15.5 B docs, on 32 machines × 64 cores. — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
- **Vicent Marti (Cursor), "Fast regex search: indexing text for agent tools", Cursor blog, 2026-03-23** — [cursor.com/blog/fast-regex-search](https://cursor.com/blog/fast-regex-search)
  - Motivation is exactly fdindex's: agent harnesses default to ripgrep, and Cursor "routinely" sees `rg` calls that take >15 s in large monorepos. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
  - Phrase-aware masks: each (trigram, doc) posting stores two 8-bit masks ("just two bytes per posting"). `locMask` has bit *i* set when the trigram starts at pos mod 8 = i, and an adjacency check is `(locMask_b << 1) & locMask_a`. `nextMask` is a bloom filter of the following chars, which gives "quadgram-like precision". The masks can saturate ("match everything"), which makes in-place updates painful. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
  - Storage: a sequential postings file plus a sorted lookup table of **n-gram hashes** to offsets. Only the lookup table is mmapped, and a hash collision can only widen a posting list, never give wrong results. The index lives on the user's machine. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
  - Freshness: the index is anchored to a git commit, and "user and agent changes are stored as a layer on top of it", so the agent reads its own writes. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
  - No index sizes and no numeric benchmarks are published (there is only an unlabeled timeline chart). — [Cursor 2026](https://cursor.com/blog/fast-regex-search)

### Inferences
- fdindex's base-tree + overlay model is the same as Cursor's commit-anchored index + change layer, and Zoekt's per-blob branch bitmask is the same as "which worktrees contain this blob". The architecture already lines up with the state of the art. What is missing is the postings and the planner.
- Scale check: ~2,900 files in a typical repo is maybe 20–60 MB of text (an assumption, not measured). Over unique blobs across 83 commits, maybe 1.1–1.5x that. A Cox-style index would be ~20% of that (single-digit to low-double-digit MB per repo). At this scale the index makes queries sub-millisecond to a few ms. The bigger relative win is not scanning the same blob 85 times.
- **Lead #1 (dedup scan, days):** before building any index, change regex/substring search to (a) take the union of blob ids across the requested worktrees, (b) search each unique blob once (memchr/regex over the stored contents, in parallel), (c) map hits back through the blob→(worktree, path) relation. This is Blackbird's dedup insight with zero index. For a query across all 85 worktrees, the expected cost is ~1 repo scan instead of 85.
- **Lead #2 (trigram index, ~1–2 weeks):** assign dense u32 *blob ordinals* per repo. Keep trigram → postings (delta-varint for short lists, Roaring for long ones), written as an immutable mmap file next to the SQLite DB (not in SQLite rows: Zoekt's 2021 lesson is that a per-entry map overhead dominates memory, and a sorted array of trigram keys + offsets is the efficient layout). Each worktree's base tree becomes a Roaring bitmap of blob ordinals (cheap, and shared across the worktrees on the same commit). A query = plan(regex) → candidate bitmap ∩ worktree bitmap → verify with the `regex` crate. Overlay files are few, so scan them directly. New blobs from new commits are appended as a small delta segment (LSM-style, see §3).
- A 32-bit trigram key split and ASCII fast-pathing (Zoekt) are cheap to copy from the start.

### Gaps
- Hound: no primary-source design or perf figures were fetched (it is known to use Cox's codesearch per repo, but this was not verified here).
- No measured latency for Zoekt or Cursor was found, only goals or charts.
- The actual fdindex unique-blob byte count and trigram selectivity on that repo were not measured. They need a quick experiment (count the unique blobs, build a throwaway trigram index, time 20 typical agent regexes vs rg).

## 2. Variable-length / sparse n-grams and higher-selectivity grams

### Takeaway
Sparse n-grams index *every* substring whose boundary bigram weights exceed its interior weights, and at query time look up only a minimal covering set. They fix trigram non-selectivity (GitHub, Cursor, ClickHouse), and Rust crates exist (`sparse-ngrams`, `syntext`). They are worth it when posting lists for common trigrams dominate. At a ~2,900-file scale that is probably not the bottleneck at first.

### Cited Findings
- GitHub sparse grams: each bigram gets a weight. Intervals whose inner weights are strictly smaller than both border weights become grams, recursively down to trigrams. A query uses only the covering grams (e.g. `arg`, `rgu`, `gum`, then `ume`/`ment` or the 6-gram `uments`). — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
- Cursor: index time `build_all` (many more keys than trigrams), query time `build_covering` (a minimal set). The weights come from a bigram frequency table built on "a couple terabytes" of OSS code, with rare pairs weighted highest. ClickHouse uses crc32 as the weight. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
- Rust crate `sparse-ngrams` (docs.rs, v0.4.0): deterministic 2–8-byte grams. `collect_sparse_grams` (all grams, for indexing) vs a minimal covering set for queries. — [sparse-ngrams README](https://docs.rs/crate/sparse-ngrams/latest/source/README.md)
- boyter/sparse_ngrams (C++, WIP), which describes itself as scalable substring/regex algorithms like those used in GitHub code search. — [github.com/boyter/sparse_ngrams](https://github.com/boyter/sparse_ngrams)
- **syntext (Rust crate, docs/ARCHITECTURE.md, v2.7.x, 2026)**: a `[u16; 65536]` bigram weight table (128 KB) trained on ~175 MB of code. Forced boundaries at whitespace/brackets/operators/quotes/underscore plus CamelCase splits. Regex queries use `build_covering_inner` (interior forced-boundary grams only) to avoid false negatives. Token-aligned queries had 0% coverage violations, but arbitrary mid-token substrings had ~16%, which is fixable by adding overlapping trigrams at ~3.5x index size. Estimated (not measured) index for a 500 MB / 100k-file corpus: ~44 MB (0.09x) forced-boundaries-only, ~152 MB (0.30x) with trigrams. Two-gram queries reach <0.1% selectivity, while common single grams like `TODO` hit ~25% of docs. — [syntext ARCHITECTURE.md](https://docs.rs/crate/syntext/latest/source/docs/ARCHITECTURE.md)
- Kim, Whang, Lee, Lee, "n-Gram/2L: A Space and Time Efficient Two-Level n-Gram Inverted Index Structure", VLDB 2005, pp. 325–336: it removes redundant position info by indexing m-subsequences, then n-grams within them. On ~1 GB databases it reports an index 1.9–2.7x smaller and queries up to 13.1x faster than a standard n-gram inverted index. A later paper notes it degrades when the text is not repetitive. — [VLDB 2005 PDF](https://www.vldb.org/conf/2005/papers/p325-kim.pdf); summary via [search result on KAIST/VLDB records](https://koasas.kaist.ac.kr/bitstream/10203/11243/1/KimMinSoo2008.pdf)

### Inferences
- syntext is the closest existing match to fdindex in Rust (regex-syntax planner, Roaring postings, hash dictionary, commit-anchored base + overlay). It is worth reading its source before writing fdindex's own (effort: a 1-day spike to evaluate; it might be embeddable or just a reference design). Its correctness caveat matters for agents: a forced-boundary-only index gives **false negatives** on mid-token substrings unless trigrams are added. Agents expect grep-exact results, so fdindex should keep plain trigrams (no false negatives) as the floor.
- A cheaper selectivity upgrade than sparse grams is Cursor's 2-byte locMask/nextMask per posting. It adds ~2 bytes per (trigram, blob) and only matters if verification time on false-positive candidates shows up in profiles. Because fdindex's base index is immutable per blob set (blobs never change content), the saturation-on-update problem Cursor describes does not apply: masks are computed once per blob.
- Ranking: plain trigrams first (lead #2), then masks (~2–3 days), then sparse grams (~1 week) only with measured need.

### Gaps
- No measured end-to-end index size or latency for sparse grams in any primary source (GitHub gives only total-system numbers; Cursor gives none; syntext gives estimates).
- "Danny Yoo" was suggested as a sparse-grams source. No source was found attributing sparse grams to him, so the attribution is unverified.

## 3. Indexing many versions: blob-level dedup, version bitmaps, incremental updates

### Takeaway
Index each unique blob once (Blackbird shards by blob SHA, Zoekt stores one copy plus a branch bitmask). Represent each version (worktree/commit) as a set of blob ids. Keep the base index immutable, and handle edits as an overlay or delta segment that is periodically compacted (Cursor, syntext). Roaring bitmaps are the standard set representation.

### Cited Findings
- Blackbird: sharding by blob SHA avoids duplication. Dedup plus delta indexing turned 115 TB into ~28 TB unique. A delta tree over repo similarity (a geometric filter, approximate MST) means each repo crawls only the blobs unique to it, >50% fewer documents. Path/branch/repo metadata is a delta-encoded tree. Results are consistent per commit (via Kafka ordering). — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)
- Zoekt: one stored copy per distinct blob, plus a per-blob branch bitmask. — [Zoekt design](https://github.com/sourcegraph/zoekt/blob/main/doc/design.md)
- Cursor: a commit-anchored index plus a layer of user/agent changes, for fast updates and startup sync. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)
- syntext incremental design: `notify_change` marks files dirty, and `commit_batch` rebuilds one in-memory overlay swapped in via `ArcSwap` (estimated 5–20 ms for ~100 dirty files). Delta segments are LSM-style: diff `base_commit`..HEAD and flush the overlay to a new segment, with a deletes sidecar for base docs. Compaction merges and drops deletes. A full reindex happens at a 30% overlay or on non-ancestor HEAD moves (rebase/amend). The planner skips the index and scans if the smallest posting list is >10% of docs. — [syntext ARCHITECTURE.md](https://docs.rs/crate/syntext/latest/source/docs/ARCHITECTURE.md)
- Roaring bitmaps: Chambi, Lemire, Kaser, Godin, "Better bitmap performance with Roaring bitmaps", Software: Practice & Experience (2016; arXiv 1402.6407, 2014): ~2x better compression than WAH/Concise and up to 900x faster intersections. Lemire, Ssi-Yan-Kai, Kaser, "Consistently faster and smaller compressed bitmaps with Roaring", SP&E 46(11), 2016, adds run containers and reports up to two orders of magnitude speedup over WAH/Concise/EWAH. — [arXiv 1402.6407](https://arxiv.org/abs/1402.6407); [arXiv 1603.06549](https://arxiv.org/abs/1603.06549)

### Inferences
- fdindex's content addressing makes the hardest part of Blackbird's design (dedup) free. Concretely:
  - Postings are keyed by **blob ordinal**, not (worktree, path). A new commit that changes 10 files adds 10 blobs to a delta segment. The other ~2,890 are already indexed. Nothing is ever re-indexed per worktree.
  - Per-worktree scope = a Roaring bitmap of base-tree blob ordinals (one per distinct base commit, so 83 bitmaps for 85 worktrees, each ~2,900 entries, i.e. a few KB). A query intersects candidates with it. Blob → path(s) resolution happens only for verified hits, through the existing SQLite facts.
  - Overlay (dirty files): (a) scan directly. With a handful of dirty files per worktree this is sub-ms and needs no index, which is the lowest effort. Or (b) once a dirty file's content is hashed into a blob, it can be indexed into an in-memory delta segment like syntext. The overlay must also *mask out* the base blob at that path, i.e. subtract its ordinal from the worktree bitmap, or there will be stale hits.
  - Compaction: blobs no longer referenced by any worktree can be dropped when segments are merged (a mark-sweep from the live worktree base trees), like syntext's delete sidecar.
- Expected payoff: index build cost ∝ unique blobs (≈1 repo plus churn), not 85 repos. Query cost ∝ candidate blobs, not files × worktrees.
- The `roaring` crate (Rust port) is the natural fit. The Rust crate's own benchmarks were not fetched.

### Gaps
- No primary source reports measured per-version filtering cost (bitmap ∩ postings) for code search specifically.
- Blackbird's exact posting-list and blob-to-path data structures are not published in detail.

## 4. Suffix arrays / FM-index (livegrep) vs trigram postings

### Takeaway
Suffix arrays (livegrep) answer literal and character-class prefixes by binary search with no false-positive candidates. But they need the corpus concatenated, a position→file map, and expensive rebuilds, which is a poor fit for fdindex's frequently changing overlays and many versions. No primary source gives size/latency figures.

### Cited Findings
- **Nelson Elhage, "Regular Expression Search with Suffix Arrays", blog.nelhage.com, 2015-02-01**: livegrep concatenates the corpus, builds suffix arrays with libdivsufsort (it replaced a radix sort that "often went quadratic"), and keeps a file content map (start, end, file). Regexes become an `IndexKey` tree of byte-range edges, which become binary-searched ranges (e.g. `[a-f][0-9]` gives 6 sub-ranges). RE2 verifies, and identical lines are deduplicated to save memory. The post gives no size/latency numbers, and path filters don't use the index. — [Elhage 2015](https://blog.nelhage.com/2015/02/regular-expression-search-with-suffix-arrays/)
- Cursor: suffix arrays need a single concatenated string plus an auxiliary position→file structure, and "dynamic updates are expensive". — [Cursor 2026](https://cursor.com/blog/fast-regex-search)

### Inferences
- A suffix array over ~N bytes needs ~4N–8N bytes (32/64-bit positions) uncompressed, vs ~0.2N for a Cox trigram index. That is general knowledge, not from the fetched sources. An FM-index (sdsl) compresses this but adds engineering and slower locate. For fdindex, trigram postings over immutable blobs dominate on effort, update story and size. Skip suffix arrays unless an "infix of any length with zero verification" requirement appears.

### Gaps
- No fetched source has measured livegrep or FM-index sizes and latencies for code. sdsl/FM-index code-search write-ups were not found within the budget.

## 5. Tantivy for code search

### Takeaway
Tantivy is a strong BM25 term engine, but its `RegexQuery` matches regex against *individual terms* in the FST term dictionary. It is not a substring/regex over raw text. Code regex search needs n-gram tokenization plus custom planning and verification anyway, so a purpose-built trigram index (a few hundred lines plus `regex-syntax` + `roaring` + `memmap2`) fits better.

### Cited Findings
- `RegexQuery` "matches all of the documents containing a specific term that matches a regex pattern" (term-level). Built via `from_pattern`/`from_regex`, and it depends on `tantivy-fst` and `regex`. — [docs.rs tantivy RegexQuery](https://docs.rs/tantivy/latest/tantivy/query/struct.RegexQuery.html)
- Tantivy's examples use an n-gram tokenizer so that "any three char in the title should be findable" (substring-style matching via n-gram terms). — [tantivy custom_tokenizer example (0.18)](https://docs.rs/crate/tantivy/0.18.0/source/examples/custom_tokenizer.rs)
- GitHub chose a custom engine after Elasticsearch took "months to index" 8 M repos and could not handle punctuation, no-stemming and regex well for code. — [GitHub 2023](https://github.blog/engineering/architecture-optimization/the-technology-behind-githubs-new-code-search/)

### Inferences
- Where tantivy *would* pay off: ranked identifier/word search (BM25 over identifier-split tokens such as camelCase/snake_case parts) for "find code about X" queries. That is a different feature from grep replacement, and it overlaps fdindex's existing symbol facts. For regex/substring, tantivy adds segment-merge machinery that fdindex's blob immutability does not need, and it gives no regex-to-ngram planner.
- Effort comparison (estimate): custom trigram index ~1–2 weeks. Tantivy plus an n-gram field plus a custom planner plus verification ~same or more, with a heavier dependency and a less natural blob-ordinal/bitmap scoping.

### Gaps
- No primary benchmark of tantivy n-gram fields for code regex was found.

## 6. Regex → literal/n-gram prefilter extraction and candidate verification

### Takeaway
Use `regex-syntax` to parse to HIR and write a Cox-style `analyze()` walker that emits an AND/OR trigram query. `regex-syntax`'s built-in `Extractor` gives only prefix/suffix literal sequences (for in-buffer prefilters), not the required-substring/n-gram query an index needs. Verify candidates with `regex` (which already uses memchr/Teddy prefilters internally).

### Cited Findings
- `regex_syntax::hir::literal`: `Extractor` pulls prefix or suffix `Seq`s from an `Hir`, and `Seq`/`Literal` are public. The docs explicitly say you can write your own extractor for cases like **n-grams or inner literals**. Heuristics: keep sequences small, prefer longer literals, and skip the optimization when byte-frequency `rank` scores are poor. — [docs.rs regex-syntax literal](https://docs.rs/regex-syntax/latest/regex_syntax/hir/literal/index.html)
- **Andrew Gallant (BurntSushi), "Regex engine internals as a library", 2023-07-05**: pattern → AST → HIR → literal `Seq` → prefilter. Literals are exact or inexact, and all-exact sequences let the engine skip the regex entirely. Infinite sequences (e.g. `bar+`) or a space literal can disable the literal optimizations. Searching uses `memchr::memmem` (Two-Way / Rabin-Karp / SIMD) for one literal, and Teddy or Aho-Corasick for many (Aho-Corasick wins at tens of thousands of literals). — [burntsushi.net/regex-internals](https://burntsushi.net/regex-internals/)
- Cox's planner rules (emptyable/exact/prefix/suffix/match, information-saving vs discarding simplification, set-size caps) are the reference algorithm. — [Cox 2012](https://swtch.com/~rsc/regexp/regexp4.html)
- syntext already implements this pattern in Rust: a `regex-syntax` HIR walker "modeled on Google Code Search's analyze()" producing an And/Or/Grams/All tree, with a literal fast path, an indexed regex path, and a full-scan fallback. — [syntext ARCHITECTURE.md](https://docs.rs/crate/syntext/latest/source/docs/ARCHITECTURE.md)
- Cursor: small classes like `[rbc]at` expand into an OR of trigrams, and broad classes break the trigram chain. — [Cursor 2026](https://cursor.com/blog/fast-regex-search)

### Inferences
- Implementation recipe for fdindex (~2–4 days within lead #2):
  1. `regex_syntax::Parser` → `Hir`.
  2. Recursive walker returning `{emptyable, exact: Option<Set<Vec<u8>>>, prefix, suffix, match: Query}` with caps (e.g. ≤16–64 strings per set, then degrade). Handle case-insensitive mode by expanding classes (Cox's measured 599 vs 25 candidates shows the cost).
  3. Simplify the boolean query, and fall back to scanning the scope when the plan is `All` or the smallest posting list covers more than ~10% of scope (syntext's threshold).
  4. Verify with `regex::bytes::Regex` per candidate blob (line-oriented, for grep-compatible output).
- Correctness property to test (proptest/fuzz, as syntext does): for random regex × random corpus, index-planned results == brute-force results (no false negatives). This should be a release gate, because agents trust grep semantics.
- Existing `search_bodies` (~42 ms) can sit on top: plan → candidate blobs → verify only inside function-body byte ranges from the SQLite facts. Expected ~1–5 ms for selective queries (an estimate, unmeasured).

### Gaps
- The exact `Extractor` limit knobs (`limit_class`, `limit_repeat`, `limit_literal_len`, `limit_total`) were not confirmed from the fetched pages.
- The ripgrep inner-literal / line-oriented prefilter details were in the unread second part of the BurntSushi post and were not captured.
- Hyperscan-style decomposition was not researched within the budget.
