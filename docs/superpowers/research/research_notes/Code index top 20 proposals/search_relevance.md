# Code search and navigation relevance (IR + SE), excluding LLM-agent retrieval

Scope: peer-reviewed or benchmark work that can improve the ranking of fdindex's `find`, `grep`, `refs`, `calls`, `impact`, `deps`, `outline`, `map`, all on a local CPU-only daemon. Items in the earlier report (Aider PPR, LocAgent BM25 tiers, SWE-agent ACI, Sourcegraph BM25F, Zimmermann ICSE 2004, RepoGraph, Agentless, SweRank) are not repeated.

Where a number is quoted it was read from the primary PDF (Portfolio, Gethers et al., CoIR, Hill et al.) or from a search-engine summary of the primary (marked "via search summary"). Nothing here has been measured on fdindex. All fdindex payoffs are estimates.

Ranked proposals (payoff / effort for a local CPU daemon; detail and sources are in the sections below):

| # | Proposal | Tools | Effort | Est. payoff | Evidence |
|---|---|---|---|---|---|
| 1 | Seeded impact: merge static importers with co-change from a seed (the diff files), interleaved 50:50 rather than union, then rank | `impact` | Low (both signals exist) | Large recall gain at the same list length | Gethers et al. ICSE 2012: IR alone P/R 7/4 at top-5 on ArgoUML; IR+history 15/14; IR+dynamic+history 17/16; recall gains up to 41% |
| 2 | Conservative identifier split (camelCase, `_`, digits, acronym run → word) plus the whole token, indexed together; skip Samurai/GenTest | `find`, `grep` | Hours | Most of the benefit of splitting at near-zero risk | Hill et al. (EMSE): conservative split has the highest precision of 8 splitters; 25% of identifiers are split correctly by every technique |
| 3 | Query-time spreading activation from lexical hits over the call/ref graph, linearly mixed with global PageRank (Portfolio's `S = λPR·PR + λSAN·SAN`) | `grep`, `find`, `map` | Low–medium | Higher precision in top-10 for NL/keyword queries | Portfolio ICSE 2011: user-rated precision 0.65 vs 0.35 for Google Code Search (p = 3e-22); no ablation of PR vs SAN |
| 4 | Linear learning-to-rank with weights fit on fdindex's own git history (features: lexical score, PPR, co-change with diff, recency, change frequency, test link) | all ranked lists | Medium (needs the eval harness) | Removes hand-tuned α/β/γ; robust across repos | Ye et al. FSE 2014: top-10 hit for >70% of bug reports on Eclipse and Tomcat with six features incl. bug-fix frequency; BugLocator/Locus show history features add 20% MAP/MRR |
| 5 | Test↔source link (strip `Test`/`Tests`/`Spec` suffix, exact name match first, co-change as fallback) and list linked tests first in `impact` | `impact`, `refs` | Low | Tests reliably surface; recall from naming alone is low | Naming convention precision 100%, recall 11% (cited by ReAssert); Van Rompaey & Demeyer CSMR 2009 compared six strategies |
| 6 | Hunk-level history: index commit messages and changed hunks per symbol, so a query term that appears in past commit messages boosts the symbol | `grep`, `find` | Medium | Natural-language terms hit code with no matching identifiers | Locus ASE 2016: change-hunk corpora improve MAP 20.1% and MRR 20.5% on average over prior methods |
| 7 | Task-context degree-of-interest (DOI): decay-weighted counts of symbols the agent read/edited in this session, used as PPR restart weights | `map`, all | Low–medium | Session-aware ranking; daemon already sees reads | Kersten & Murphy FSE 2006: statistically significant productivity gain in 16 industry programmers (edit-ratio number not verified) |
| 8 | Optional small code embedding model (CodeRankEmbed 137M or jina-code-v2 161M) as a fourth tier for NL queries only, behind a feature flag | `grep` NL mode | Medium–high | Large on NL→code queries; little on identifier queries | CoIR: BM25 avg NDCG@10 29.79 vs E5-base 110M 50.90; CodeRankEmbed 60.1 (vendor) |
| 9 | Query expansion: add identifiers that co-occur with the query term in the same symbol bodies or commits (pseudo-relevance feedback), NLP2API-style | `grep` | Medium | Moderate MRR gain for vague queries | NLP2API ICSME 2018: Top-10 50% → 69%, MRR 0.32 → 0.47 |

## Identifier splitting/expansion and query reformulation

### Takeaway
For code that follows camelCase/snake_case conventions (Swift, TypeScript, Elm), a conservative splitter plus the unsplit token captures most of the value; dictionary/frequency splitters (Samurai, GenTest) only win on same-case "hard" identifiers. Query reformulation with API/identifier names measurably helps vague natural-language queries (+19 pp Top-10, +0.15 MRR in NLP2API), and fdindex can approximate it locally with corpus co-occurrence instead of Stack Overflow.

### Cited Findings
- Hill, Binkley, Lawrie, Pollock, Vijay-Shanker, "An Empirical Study of Identifier Splitting Techniques" (Empirical Software Engineering; preprint read). They built a public oracle and compared Samurai (two configs), GenTest (two dictionary sizes), INTT, Dynamic Time Warping, Greedy and ConservativeSplit on 2,663 identifiers in C, C++ and Java. — [Hill et al. preprint](https://www.eecis.udel.edu/~pollock/879tainsef13/idsplittjournal.pdf)
- In that study, "25% of the identifiers are correctly split by all techniques", mainly camel case, underscore and common words. — [Hill et al.](https://www.eecis.udel.edu/~pollock/879tainsef13/idsplittjournal.pdf)
- "The approach that yields the highest precision is CS [ConservativeSplit], followed by Samurai and INTT." For accuracy and F-measure, GenTest (large dictionary) and Samurai (all) are best and are statistically tied; both versions of Samurai, GenTest-lg and INTT split more than 75% of identifiers perfectly. — [Hill et al.](https://www.eecis.udel.edu/~pollock/879tainsef13/idsplittjournal.pdf)
- For hard identifiers (splits beyond conservative splitting), DTW, GenTest and small-dictionary Greedy perform best; "for codes that more closely follow naming conventions, Samurai's slight edge" applies. Configuration choice has a significant effect. — [Hill et al.](https://www.eecis.udel.edu/~pollock/879tainsef13/idsplittjournal.pdf)
- Spiral (JOSS 2018) is an open-source Python package bundling delimiter, Samurai and Ronin splitters; Ronin is derived from Samurai and uses token frequencies. — [Spiral, JOSS](https://joss.theoj.org/papers/10.21105/joss.00653)
- Rahman & Roy, "Effective Reformulation of Query for Code Search using Crowdsourced Knowledge and Extra-Large Data Analytics" (NLP2API), ICSME 2018. Baseline NL queries: 50% Top-10 accuracy, MRR 0.32. Reformulated with suggested API class names: max 69% Top-10, MRR 0.47 (+37% and +47% relative). 48% of queries improved, 27% preserved. API suggestion itself: 82% Top-10 on 310 queries. (Via search summary of the paper.) — [arXiv 1807.08798](https://arxiv.org/pdf/1807.08798); [replication package](https://github.com/masud-technope/nlp2api-replication-package)
- The 69% figure is the maximum over reformulation lengths, not a fixed setting. — [ar5iv HTML](https://ar5iv.labs.arxiv.org/html/1807.08798)
- RACK (Rahman, Roy, Lo) reports 83% Top-10 for API suggestion on 175 queries (different dataset and metric). (Via search summary.) — [SMU record](https://ink.library.smu.edu.sg/sis_research/4323)

**Application to fdindex.**
- Splitting (proposal #2): FTS5 tokenizer emitting both the whole identifier and its conservative parts (`InfraPreflight` → `infrapreflight`, `infra`, `preflight`; `HTTPClient` → `http`, `client`; `tofu2` → `tofu`, `2`). This is the "split qualified ids" BM25 tier from the earlier report, with evidence that the simplest splitter has the best precision. Effort: hours. Payoff: fewer zero-hit queries; low risk of false matches. Do not port Samurai/GenTest unless the eval harness shows many same-case misses (Elm/Elixir use few same-case compounds).
- Expansion (proposal #9): NLP2API's source of expansions (Stack Overflow) is not available offline. A local analogue: for query term t, take the top-k identifier tokens with highest PMI against t inside symbol bodies and commit messages, add them with weight < 1 (pseudo-relevance feedback). Effort: medium. Payoff: moderate, mostly for NL queries from agents.

### Inferences
- Abbreviation expansion (e.g., `cfg` → `config`) can be mined from the repo itself: pairs of tokens that share a prefix and co-occur as types/variables (`let cfg: Config`). This is cheap given tree-sitter facts, but I found no measured gain for search ranking specifically.
- Agents mostly issue identifier-like queries, so splitting matters more than NL reformulation; reformulation matters for `grep` over bodies with task text.

### Gaps
- LINSEN (Corazza et al.) and TRIS (Guerrouj et al.) accuracy figures were not retrieved; I found only titles. [TRIS record](https://crihn.openum.ca/s/533)
- No paper found that measures the end-to-end retrieval (MRR) gain from better splitting over conservative splitting; Hill et al. measure split accuracy only.
- The exact venue/year of Hill et al. (I believe EMSE 2014) is not confirmed by the preprint text I read.

## Classic ranking with structural signals, feature location and bug localization IR

### Takeaway
Three lines of work give fdindex directly portable signals: Portfolio's query-seeded spreading activation mixed with PageRank; bug-localization rankers that add version-history features (bug-fix frequency, similar past changes) to lexical similarity; and change-hunk indexing (Locus). All are CPU-cheap linear models, and fdindex already has every input.

### Cited Findings
- McMillan, Grechanik, Poshyvanyk, Xie, Fu, "Portfolio: Finding Relevant Functions and Their Usages", ICSE 2011. Ranking = keyword (VSM/TF-IDF word-occurrence) hits as initial nodes, then PageRank over the function call graph and spreading activation (SAN) from the hits; "The combined rank is S = λPR·‖π‖PR + λSAN·‖π‖SAN". SAN edge weight w_ij = 0.8 in their example, so activation decays with distance from the matched functions. — [ICSE'11 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE11-Portfolio.pdf)
- Portfolio evaluation: 49 professional C++ programmers, 15 tasks, top-10 results rated on a 4-level scale. Confidence mean 2.86 (Portfolio) vs 1.97 (Google Code Search), p = 4.2e-108; precision mean 0.65 vs 0.35, p = 3e-22. Also compared with Koders, with significance. No ablation separates PageRank from SAN. — [ICSE'11 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE11-Portfolio.pdf)
- Caveat: Portfolio's UI also visualized call chains, so the user study measures ranking plus presentation. — [ICSE'11 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE11-Portfolio.pdf); [demo paper](https://www3.nd.edu/~cmc/papers/portfolio_demo.pdf)
- Zhou, Zhang, Lo, "Where Should the Bugs Be Fixed?" (BugLocator), ICSE 2012. Revised VSM (rVSM) that favors longer files, combined with similarity to previously fixed similar bug reports. Relevant buggy files ranked in the top 10 for 62.60% of Eclipse 3.1 bugs among 12,863 files. (Via search summary.) — [SMU record](https://ink.library.smu.edu.sg/sis_research/1531)
- Ye, Bunescu, Liu, "Learning to Rank Relevant Files for Bug Reports using Domain Knowledge", FSE 2014. Weighted combination of six features (textual similarity, API-enriched similarity, collaborative filtering from past reports, class-name match, bug-fixing recency and bug-fixing frequency), weights learned from previously fixed reports. Correct file in top 10 for >70% of bug reports on Eclipse Platform and Tomcat; outperforms three prior methods. Extended in TSE 42(4), 2016. (Via search summaries; MAP values not retrieved.) — [slides](https://www.slideshare.net/slideshow/learning-to-rank-relevant-files-for-bug-reports-using-domain-knowledge/41490495); [similarity-measure case study re-implementing it](https://arxiv.org/pdf/1808.02911)
- Wen, Wu, Cheung, "Locus: Locating Bugs from Software Changes", ASE 2016. Indexes change hunks (and commit logs) as two corpora, ranks with VSM and combines; locates the inducing change in top 5 for 41.0% of bugs; MAP and MRR improved by 20.1% and 20.5% on average over prior work on six projects. (Via search summary.) — [ASE'16 preprint](https://cse.hkust.edu.hk/faculty/scc/publ/ase16-Locus-preprint.pdf)
- A 2025 survey covers the shift of IR-based bug localization toward deep models; the classic features above remain the CPU-cheap baseline. — [Survey, arXiv 2505.00144](https://arxiv.org/pdf/2505.00144)
- Structured IR (field-weighted retrieval of identifiers, comments, etc.) for localizing changes is studied in arXiv 1811.12669. — [arXiv 1811.12669](https://arxiv.org/pdf/1811.12669)

**Application to fdindex.**
- Proposal #3 (Portfolio SAN): after `grep`/`find` produce lexical hits H, run 2–3 pulses of activation over the symbol graph (calls + refs, both directions, decay 0.5–0.8, threshold) and return `score = a·lexical + b·SAN + c·log PageRank`. This promotes the caller/callee chain around matches and demotes isolated text matches. It is a query-time personalized PageRank variant, cheaper (bounded hops) and reusable for `calls`/`refs` ordering. Effort: 1–2 days. Payoff: medium (user study only, no ablation).
- Proposal #4 (LTR): Ye et al.'s feature set maps one-to-one onto fdindex data: lexical (BM25 over split ids and bodies), "API-enriched" (BM25 over the types in a symbol's signature), collaborative filtering (similarity of the query to past commit messages that touched the symbol), name match, recency and change frequency from git. A linear model or small LambdaMART fit on history (commit message → touched symbols) runs in microseconds per candidate. Effort: medium, after the eval harness. Payoff: replaces hand-tuned α/β/γ.
- Proposal #6 (Locus): store per-symbol "history text" (commit subjects plus changed-hunk tokens) as a second BM25 field. Query terms from task text match the history of a symbol even when identifiers do not. Effort: medium (hunk→symbol mapping via tree-sitter line ranges). Payoff: medium.

### Inferences
- BugLocator's "longer files more likely buggy" prior is a bug-proneness signal, not a relevance signal for navigation; skip it for `find` but consider it for `impact` ordering.
- Change frequency and recency appear as useful features in every history-aware bug localizer found; this supports adding them as LTR features rather than as fixed boosts.

### Gaps
- Original MAP/MRR tables for BugLocator and Ye et al. were not retrieved (PDFs not fetched); only Top-10 hit rates are confirmed.
- Sourcerer, CodeHow (Lv et al. ASE 2015), Dit et al.'s feature-location survey (JSEP 2013) and Poshyvanyk's LSI+dynamic (PROMESIR) were not researched within the call budget; I have no verified numbers for them.

## Learning-to-rank, weak supervision and small embedding models on CPU

### Takeaway
On CoIR, BM25 averages 29.79 NDCG@10 while 110M-parameter general embedders reach 37–51 and 137–161M code-specific embedders report ~58–60 (vendor numbers). Gains are concentrated in NL→code and code→text tasks; BM25 is competitive on some code-to-code and Q&A tasks. A 110–160M model is feasible on CPU for a ~3k-file repo, but given LocAgent's finding that dense alone underperforms lexical+graph for localization, embeddings belong as an optional tier after BM25, history and graph signals.

### Cited Findings
- Li et al., "CoIR: A Comprehensive Benchmark for Code Information Retrieval Models" (arXiv 2407.02883, v3; ACL 2025 per later versions — venue not verified in the text read). Ten datasets, eight tasks, NDCG@10. — [arXiv 2407.02883](https://arxiv.org/pdf/2407.02883)
- CoIR Table 3, NDCG@10 average: BM25 29.79; Contriever (110M) 36.40; E5-base (110M) 50.90; BGE-base (110M) 42.77; GTE-base (110M) 36.75; UniXcoder (123M) 37.33; BGE-M3 (567M) 39.31; E5-Mistral (7B) 55.18; OpenAI-Ada-002 45.59; Voyage-Code-002 56.26. — [CoIR](https://arxiv.org/pdf/2407.02883)
- Per task, BM25 vs E5-base: Apps 0.95 vs 11.52; CosQA 13.96 vs 32.59; Synthetic Text2SQL 16.92 vs 52.31; CodeSearchNet 26.75 vs 67.99; CSN-CCR 34.69 vs 56.87; CodeTrans-Contest 50.13 vs 62.50; CodeTrans-DL 8.69 vs 21.87; StackOverflow QA 56.80 vs 86.86; CodeFeedback-ST 54.32 vs 74.52; CodeFeedback-MT 34.73 vs 41.99. UniXcoder beats BM25 by much less on Q&A (StackOverflow 44.67, below BM25's 56.80). — [CoIR](https://arxiv.org/pdf/2407.02883)
- CoIR efficiency (GPU): 110M models embed in ~7.4–7.8 ms per instance with a 0.3 GB index for 156k docs (768-dim); E5-Mistral 1,840 ms and 2.3 GB. — [CoIR](https://arxiv.org/pdf/2407.02883)
- CodeRankEmbed (137M, from Arctic-Embed-M-Long, InfoNCE on 21M-pair CoRNStack, 8192 context): CodeSearchNet MRR 77.9, CoIR NDCG@10 60.1. Same table: Jina-Code-v2 (161M) CSN 67.2 / CoIR 58.4; CodeSage-Large (1.3B) CoIR 59.4. These are the model authors' numbers. — [CodeRankEmbed model card](https://huggingface.co/nomic-ai/CodeRankEmbed)
- Later, smaller-subset evaluation: on NanoCosQA BM25 nDCG@10 0.3049 vs a dense model 0.6733; on NanoApps 0.0084 vs 0.2528 (leaderboard, not peer reviewed). — [NanoCoIR](https://hakari-bench-leaderboard.hf.space/docs/benchmark-tasks/NanoCoIR/NanoCosQA)
- Plain BM25 (k1 1.5, b 0.75) gets 0.2575 on CoIR-Go and 0.371 on CoIR-Java in a 2026 arXiv paper that argues tokenization fixes close part of the gap. — [arXiv 2605.18561](https://arxiv.org/pdf/2605.18561)

**Application to fdindex (proposal #8).** CoIR's queries are NL docstrings/questions over snippet corpora, unlike agent navigation queries, which are mostly identifiers. For a ~2,900-file repo with perhaps 30–60k symbols, embedding all symbol bodies with a 137M model on Apple-silicon CPU is a one-time cost on the order of minutes (est., not measured) and an index of tens of MB at 768-dim f32 (est.); per-query embedding is one forward pass. Blob-keyed caching makes embeddings shareable across worktrees, like other facts. Effort: medium–high (ONNX/candle runtime, model download ~0.5 GB, versioning). Payoff: high for NL `grep`, low for name lookups. Gate it behind the eval harness.

### Inferences
- Git history is a free weak-supervision source for both LTR and embedding fine-tuning: (commit subject, touched symbols) pairs. Ye et al. train on past fixed bug reports in the same way. A linear/GBDT ranker over the ~6–10 features already available is the best payoff here; fine-tuning embeddings is not.
- The CoIR spread across tasks (BM25 beats UniXcoder on StackOverflow QA) shows that model choice matters more than "dense vs sparse"; E5-base, a general model, beats code-specific UniXcoder on average.

### Gaps
- No measured CPU latency for these models was found; CoIR reports GPU only.
- nomic-embed-code and CodeT5+ embedding (110M) CoIR numbers were not retrieved.
- No peer-reviewed study found of GBDT/LambdaMART code search trained purely on git history for symbol navigation; the closest are bug-localization LTR papers.

## Change impact analysis precision/recall and test-to-code traceability

### Takeaway
Single-technique impact analysis has low precision and recall at short cut points; combining a textual/static candidate set with history-based co-change from a seed entity roughly doubles both at top-5/top-10. The combination rule that worked was interleaving (N/2 from each), not a union. Test-to-code links via naming conventions are precise but low-recall, so fdindex should combine naming with co-change and imports.

### Cited Findings
- Gethers, Dit, Kagdi, Poshyvanyk, "Integrated Impact Analysis for Managing Software Changes", ICSE 2012 (Zurich). Inputs: a change request indexed by LSI (IRCR), an execution trace (DynCR), and one verified seed method mined against past commits with association rules (Histseed). Method-level gold sets from ArgoUML, jEdit, muCommander, JabRef. — [ICSE'12 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE12-ImpactAnalysis.pdf); [online appendix](https://www.cs.wm.edu/semeru/data/icse2012-impact-analysis)
- Combination rule: "each technique equally" contributes; N/2 highest-ranked methods from each, duplicates appear once (50:50 ratio used for ArgoUML). — [ICSE'12 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE12-ImpactAnalysis.pdf)
- Table III, ArgoUML, precision/recall %: top-5 IRCR 7/4, IRCR+Dyn 11/7, IRCR+Hist 15/14, all three 17/16; top-10 6/6, 8/10, 12/19, 13/22; top-40 4/18, 5/28, 6/33, 7/41. jEdit top-10: IRCR 9/13 vs all three 14/37; top-40 5/30 vs 7/75. — [ICSE'12 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE12-ImpactAnalysis.pdf)
- Reported overall gains: statistically significant improvements in precision and recall up to 17% and 41%. For IR+history, only the recall gain was significant across all systems; precision gain was significant on ArgoUML, the largest system. — [ICSE'12 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE12-ImpactAnalysis.pdf)
- Example: a gold method ranked 179th by IR moved to position 1 using history from a seed (confidence 1, support 2). — [ICSE'12 PDF](https://www.cs.wm.edu/~denys/pubs/ICSE12-ImpactAnalysis.pdf)
- Test-to-code: Van Rompaey & Demeyer, "Establishing Traceability Links between Unit Test Cases and Units under Test", CSMR 2009, compare six strategies: naming conventions, fixture element types, static call graph, last call before assert (LCBA), lexical analysis, and co-evolution. — [Demeyer publications](https://win.uantwerpen.be/~sdemey/Pubs/summ/VanRompaeyCSMR2009.html)
- Naming-convention linking precision 100% but recall only 11% (as cited by ReAssert, from White et al.). — [ReAssert, arXiv 2011.09784](https://arxiv.org/pdf/2011.09784)
- Naming conventions, fixture types, call graphs and LCBA are described as "very situational"; naming fails when projects do not follow the convention. — [Springer EMSE 2021 article](https://link.springer.com/article/10.1007/s10664-021-10079-1); [word-embedding test-to-code traceability, 2019](https://www.inf.u-szeged.hu/~gertom/Kutatas/GBH19.pdf)

**Application to fdindex.**
- Proposal #1: `impact` today lists transitive importers plus co-change. Make it a ranked merge: seed = files/symbols in the worktree diff (or the queried symbol); list A = static importers ordered by graph distance and PPR; list B = co-change by confidence `P(B|A)` with support ≥ 2 and mass commits filtered; interleave N/2 from each, then attach the reason (`imports`, `co-changed 7/9`). Effort: low. Payoff: Gethers' numbers suggest about 2× precision and 3–4× recall at top-5 vs a single source (at method level, Java; transfer unverified).
- Proposal #5: test edges by (1) name match after stripping `Test(s)`/`Spec`/`_test`, (2) test files importing the target, (3) co-change between test and source. In `impact`, always list linked tests in a dedicated, uncapped "tests" group. Effort: low. Payoff: high for agents, since running the right tests is the main use of `impact`.

### Inferences
- Gethers' history component needs only one verified seed; fdindex always has seeds (the diff, or the symbol asked about), so the "best-fit" scenario is the default for fdindex.
- Dynamic analysis has no counterpart in fdindex; test linkage can partly stand in for it (tests that exercise a symbol are an approximation of execution traces).

### Gaps
- Kagdi's and Hassan & Holt's (ICSM 2004) change-propagation precision/recall figures were not retrieved within budget.
- No study found that measures test-link quality for Swift/XCTest or Elm-test naming specifically.

## Developer-behaviour signals: recency, degree of interest, navigation history

### Takeaway
Mylyn's degree-of-interest model (interaction counts with decay, per task) produced a statistically significant productivity gain in a field study of 16 industry programmers; it is the basis for treating "what the agent touched this session" as a ranking prior. fdindex can implement DOI cheaply as PPR restart weights from reads and edits.

### Cited Findings
- Kersten & Murphy, "Using Task Context to Improve Programmer Productivity", SIGSOFT FSE-14, November 2006, DOI 10.1145/1181775.1181777. Field study of sixteen industry programmers with Mylar (later Mylyn); the productivity increase was statistically significant. — [Crossref](https://api.crossref.org/works/10.1145%2F1181775.1181777); [PDF mirror](https://www.st.cs.uni-saarland.de/edu/softmine2007/Papers/mylar.pdf)
- The paper received the ACM SIGSOFT Impact Paper Award (2022). — [UBC CS news](https://www.cs.ubc.ca/news/2022/12/drs-gail-murphy-and-mik-kersten-receive-sigsoft-impact-paper-award)
- The earlier "Mylar: a degree-of-interest model for IDEs" (AOSD 2005) received the 2015 AOSA Most Influential Paper award. — [UBC CS award](https://www.cs.ubc.ca/award/2015/03/aosa-most-influential-paper-award)
- The task-focused interface concept: interaction history filters and ranks the program elements shown. — [Wikipedia: Task-focused interface](https://en.wikipedia.org/wiki/Task-focused_interface)
- Ye et al. (FSE 2014) used bug-fixing recency and frequency as ranking features; Locus uses change history directly. — [Ye et al. slides](https://www.slideshare.net/slideshow/learning-to-rank-relevant-files-for-bug-reports-using-domain-knowledge/41490495); [Locus preprint](https://cse.hkust.edu.hk/faculty/scc/publ/ase16-Locus-preprint.pdf)

**Application to fdindex (proposal #7).** Keep a per-session (per-agent tab) DOI map: `doi(s) = Σ w_event · decay^(events since)`, with edit > read > appeared-in-result. Feed DOI into the PPR restart vector for `map` alongside diff files, and as an LTR feature elsewhere. Effort: low–medium (needs a session id on tool calls). Payoff: medium; avoids re-showing files the agent has already read (or deliberately shows them first, depending on the tool).

### Inferences
- Agents re-read the same files often; DOI could also drive a "seen" demotion in `map` output so the token budget goes to unseen but relevant files. No study measures this for agents.

### Gaps
- The FSE 2006 edit-ratio numbers were not retrieved (PDF not read within budget).
- No peer-reviewed work found on navigation-history ranking for LLM agents (out of scope here by assignment).
