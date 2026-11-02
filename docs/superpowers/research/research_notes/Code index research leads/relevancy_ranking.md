# Result relevancy and ranking for fdindex (a code index for LLM coding agents)

Scope: ranking files/symbols, context selection, and localization for agents that call `map`, `find`, `grep`, `refs`, `calls`, `impact`, `deps`, `outline`, `read`. Research date 2026-11-01. 15 tool calls (search plus primary-source fetches). Where a number comes only from a secondary summary, that is flagged.

---

## Q1. Graph ranking for code: personalized PageRank seeded from task context (Aider repo-map and similar)

### Takeaway
Aider's repo-map, the most widely copied design, does not use plain PageRank. It runs **personalized** PageRank over a file graph whose edges are identifier references, and it weights each edge by (a) whether the identifier appears in the user's request (x10), (b) whether the referencing file is in the chat (x50), and (c) identifier distinctiveness, with sqrt-damped reference counts. The ranking flows down to (file, identifier) definition pairs, and a binary search fits the result to a token budget. fdindex's `map` uses plain file-level PageRank, so it is missing exactly the task-conditioning that Aider relies on.

### Cited Findings
- **Aider, "Building a better repository map with tree sitter" (Paul Gauthier, blog, 2023-10-22).** Tree-sitter extracts definitions and references. Files are nodes and dependency edges connect them. A graph-ranking algorithm picks the most-referenced identifiers. The output is files plus key symbols with "critical lines" of each definition and elided regions. The budget is `--map-tokens`, default 1k. The post reports **no quantitative evaluation**. — [Aider blog](https://aider.chat/2023/10/22/repomap.html)
- **Aider `repomap.py` (current source, `get_ranked_tags`), exact constants:** — [aider/repomap.py](https://raw.githubusercontent.com/Aider-AI/aider/main/aider/repomap.py)
  - Personalization vector: `personalize = 100 / len(fnames)`. Each chat file gets `+= personalize`. Each file mentioned in the request gets `max(current, personalize)`. A path component that matches a mentioned identifier adds `personalize` once more.
  - Per-identifier edge multiplier `mul = 1.0`. Identifier mentioned in the request: `mul *= 10`. snake/kebab/camel name with length >= 8: `mul *= 10`. Leading underscore: `mul *= 0.1`. Defined in more than 5 files: `mul *= 0.1`.
  - If the referencing file is a chat file: `use_mul *= 50`.
  - Reference count is dampened: `num_refs = sqrt(num_refs)`. Edge weight = `use_mul * num_refs`. A definition with no references gets a self-edge of weight 0.1.
  - Rank goes to definitions: `rank(dst, ident) += src_rank * edge_weight / total_out_weight`. Each source node's PageRank is split across its out-edges in proportion to weight, so the output ranks **(file, symbol)** pairs, not only files.
  - Token fitting: binary search over the number of tags. Initial guess `max_map_tokens // 25`. Accept when within 15% of the budget.
- **RepoGraph (Ouyang et al., ICLR 2025).** A line-level repository graph (definition and reference nodes, invoke/contain edges). It retrieves k-hop "ego-graphs" around search terms and adds them as context to existing frameworks. Reported gains on SWE-bench Lite: Agentless+GPT-4o went from 27.33% to 29.67% resolved (82 to 89 instances), with cost per instance going from $0.34 to $0.39. SWE-agent went from 18.33% to 20.33%. AutoCodeRover went from 19.00% to 21.33%. Agentless file-level localization went from 68.7% to 74.3% and function-level from 51.0% to 54.0%. Line-level moved less, from 34.3% to 36.7%. (The AutoCodeRover figures came from search-result extraction that was partly garbled. Check them against Table 2.) — [arXiv 2410.14684](https://arxiv.org/pdf/2410.14684); [ICLR proceedings](https://proceedings.iclr.cc/paper_files/paper/2025/hash/4a4a3c197deac042461c677219efd36c-Abstract-Conference.html)
- **LocAgent (Chen et al., arXiv 2503.09089, 2025; listed as ACL 2025 by some secondary sources, not confirmed here).** A heterogeneous graph with file/class/function nodes and contain/import/invoke/inherit edges. Removing multi-hop traversal (`TraverseGraph`) lowers Qwen2.5-7B-ft results from 88.32 to 86.13 File@5, from 82.85 to 78.47 Module@10, and from 71.53 to 66.06 Function@10. Using only "contain" relations, or only 1 hop, also hurts (Function@10 66.42 and 66.79). Graph traversal helps most at the **symbol** level, less at the file level. — [arXiv 2503.09089v2 HTML](https://arxiv.org/html/2503.09089v2)

### Inferences
- **Application A (top priority; low effort, high payoff): make `map` personalized.** fdindex already has the symbol reference graph and a symbol PageRank. Add a personalization vector built from task context: files the agent opened or edited, files in the uncommitted diff, `boost_files`, and files that define identifiers in `boost_terms` or the user request. Then reweight edges with Aider's multipliers (x10 mentioned identifier, x10 long distinctive name, x0.1 for underscore-private or for names defined in more than 5 places, x50 for edges from context files, sqrt of the reference count). Today `boost_files`/`boost_terms` seem to act as post-hoc boosts. Folding them into the random walk's restart vector also lifts the *neighbors* of the boosted items, which is the point. Expected payoff: the map stops showing the same globally central files for every task. This is the most direct transfer of a widely used, battle-tested design. No published ablation measures it, so measure it on fdindex's own eval. Effort: about a day. It is a PageRank call with a restart vector and new edge weights.
- **Application B (low effort): rank (file, symbol) pairs, not files.** Use Aider's rank-distribution step (split each file's rank to the definitions its incoming edges reference). Then the token budget is spent on the specific signatures that context files actually use, not every export of a central file.
- **Application C (medium effort): k-hop ego-graph expansion in `impact`/`calls` ordering.** RepoGraph and LocAgent both show measurable but modest gains (about +2 pp resolve, +5 pp file-loc) from neighborhood context. Order `calls`/`refs` results by the personalized PPR score of the far endpoint, so the most task-relevant callers survive truncation.
- HITS and other centralities: no 2022–2026 agent paper found that compares HITS to PageRank for this use. PPR is the evidence-backed choice.

### Gaps
- No source found that A/B-tests Aider's personalization against plain PageRank. The design is practitioner-validated, not benchmarked.
- CodexGraph (graph DB plus Cypher queries for agents): only a garbled secondary figure (12.06% SWE-bench Lite) was found. It was not verified and should not be cited.
- GraphCoder, RepoHyper, CodeRAG (2025): not reached within the tool budget.

---

## Q2. Repository-level retrieval for LLM agents: which signals and tool designs measurably raised localization or resolve rates

### Takeaway
On SWE-bench Lite, the biggest localization lever is a good **lexical entity search over qualified names**. In LocAgent's ablation, removing `SearchEntity` costs about 19 pp File@5, and removing only its BM25 layer costs about 13 pp. Graph traversal comes second (about 4–5 pp at function level). Trained retrieve-and-rerank (SweRank) now beats agentic localization at function level. Hierarchical localization (file, then class/function, then line), as in Agentless, is cheap and competitive.

### Cited Findings
- **LocAgent sparse hierarchical entity index**, searched in order: (1) fully qualified entity ID (`src/utils.py:MathUtils.calculate_sum`), (2) a short-name dictionary from name to all nodes, (3) a **BM25 inverted index over entity IDs**, (4) a chunk index that maps code chunks to entities for terms that are not in names (for example globals). `SearchEntity` returns "fold" (IDs only) when there are more than 3 hits, and full code when there are 3 or fewer, with a "preview" level between. — [arXiv 2503.09089v2](https://arxiv.org/html/2503.09089v2)
- **LocAgent ablation (Qwen2.5-7B-ft; File@5 / Module@10 / Function@10):** full 88.32/82.85/71.53. Without SearchEntity: 68.98/61.31/53.28. Without BM25 index: 75.18/68.98/60.22. Without TraverseGraph: 86.13/78.47/66.06. Without RetrieveEntity: 87.59/81.39/69.34. — [arXiv 2503.09089v2](https://arxiv.org/html/2503.09089v2)
- **LocAgent SWE-bench Lite (Claude-3.5):** File@1 77.74, File@5 94.16, Function@10 77.37. Comparison baselines with Claude-3.5: OpenHands File@1 76.28 / Func@10 70.07; SWE-agent 77.37 / 64.60; MoatlessTools 72.63 / 64.96. The best embedding-only baseline, CodeRankEmbed, has File@1 52.55. The fine-tuned Qwen2.5-32B model reaches File@5 92.70 at about 86% lower cost than proprietary models. The abstract claims +12% Pass@10 in downstream issue resolution. On Loc-Bench, Agentless (Claude-3.5) is weakest: File@5 67.50, Func@10 42.68. — [arXiv 2503.09089v2](https://arxiv.org/html/2503.09089v2); [abstract](https://arxiv.org/abs/2503.09089)
- **SweRank (Salesforce, arXiv 2505.07849, 2025).** A bi-encoder retriever (SweRankEmbed) plus a listwise LLM reranker (SweRankLLM), trained on SweLoc (issues paired with the code they changed). The model card reports SWE-bench Lite Func@10 82.12 for embedding only (7B) and **88.69 with the 32B reranker**, and LocBench Func@15 76.25. These are vendor numbers from the model card and were not checked against the paper tables. SweRank+ (arXiv 2512.20482) extends it to multilingual. — [arXiv 2505.07849](https://arxiv.org/abs/2505.07849); [GitHub](https://github.com/SalesforceAIResearch/SweRank); [SweRank+](https://arxiv.org/pdf/2512.20482)
- **Agentless (Xia et al., 2024).** Three-step hierarchical localization (files, then classes/functions, then edit lines), then repair and patch validation. 27.33% (82/300) on SWE-bench Lite at about $0.34 per issue with GPT-4o. Later 40.7% with Claude 3.5 Sonnet (repo README). — [GitHub OpenAutoCoder/Agentless](https://github.com/openautocoder/agentless)
- **AutoCodeRover (Zhang et al., ISSTA 2024).** An AST-aware search API (search_class, search_method_in_class, and so on) plus optional spectrum-based fault localization when tests exist. About 19% on Lite at launch (April 2024), 30.67% in June 2024, and the README now claims 37.3% Lite and 46.2% Verified at under $0.70 per task. — [GitHub AutoCodeRoverSG](https://github.com/AutoCodeRoverSG/auto-code-rover)
- **RepoCoder (Zhang et al., EMNLP 2023).** Iterative retrieve-generate for completion: the model's draft is used as the next retrieval query. More than 10% over the in-file baseline in all settings (abstract). A secondary review says sparse and dense retrievers performed about the same. — [ACL Anthology](https://aclanthology.org/2023.emnlp-main.151); [arXiv](https://arxiv.org/abs/2303.12570v3)

### Inferences
- **Application D (top priority; low–medium effort): put LocAgent's 4-tier lookup in `find`/`grep`.** Today `find` is exact or regex and `grep` is prefix search. Add tier (3), BM25 over **fully qualified symbol IDs with identifiers split on camelCase/snake_case** (`InfraPreflight.checkTofu` → `infra preflight check tofu`), and tier (4), body-chunk fallback that maps back to the enclosing symbol. Fall through in order: exact qualified ID, short name, BM25 on IDs, chunk. The BM25 layer alone was worth about 13 pp File@5 in LocAgent. This is the best-evidenced single change in this survey. Effort: an inverted index over symbol IDs (a few thousand to a few hundred thousand docs) is small. SQLite FTS5 with a custom tokenizer, or tantivy, is enough.
- **Application E (low effort): adaptive verbosity in `find`/`grep`.** Copy SearchEntity: IDs only when there are more than 3 hits, signature preview at 2–3, full body at 1. This also matches SWE-agent's finding that summarized output beats iterative output (Q5).
- **Application F (medium effort): make `localize` hierarchical (file, then symbol, then line).** Agentless shows that a cheap fixed pipeline is competitive. fdindex could offer a mode that returns top files, then top symbols inside those files, under one budget, not a flat list.
- **Application G (high effort, optional): a learned reranker.** SweRank's listwise reranker is the current state of the art for function-level localization (Func@10 about 88.7 on Lite, vendor-reported), but a 7B–32B model in the daemon is expensive. Revisit only after D and A are measured.
- RepoCoder's lesson for agents: let the agent pass its draft or the diff as the query (see Q4). Drafted code shares identifiers with the target.

### Gaps
- SWE-agent's Lite/Verified ablations for "search tool vs none" exist (Q5), but no OpenHands, Moatless, or AutoCodeRover paper gave a clean per-signal ablation in what I read.
- Moatless Tools (semantic vector search plus code-span context) has no paper with ablations. Only LocAgent's baseline row (File@1 72.63) was found.
- CoSIL, OrcaLoca, CoRet (call-graph-guided localization, 2025): not reached or not found.

---

## Q3. Lexical plus structural ranking: BM25 and BM25F over identifiers, plus centrality and git signals; production code search

### Takeaway
Sourcegraph's 2025 move from heuristic ranking to **BM25F with symbol and filename fields boosted by adding 5 to term frequency** gave "roughly 20%" improvement on all internal metrics. It beat a weighted sum of per-field BM25 scores, which over-rewarded matches on several fields. BM25F with field boosts is the proven production baseline for lexical code ranking, and graph and git signals should be blended on top as priors.

### Cited Findings
- **Julie Tibshirani, "Keeping it boring (and relevant) with BM25F," Sourcegraph blog, 2025-04-04 (Sourcegraph 6.2).** Content, symbol definitions, and filenames are treated as one combined BM25F field. Symbol and filename matches add **5** to term frequency, and content counts 1. They rejected `content + 2.5·symbols + 5·filenames` (separate per-field BM25 sum) because it over-rewards multi-field matches. Line-level scoring uses the same boosts, with line length as the document length, to choose which chunks to show first. The boost was chosen from a small grid and ranking was "not very sensitive" to its exact value. The result was "roughly 20% improvement across all key metrics" against their prior ranking, from internal evals that also compared embeddings and semantic reranking. Zoekt does no index-time tokenization: the query induces splits, so "create pthread" matches `pthread_create()`. IDF is computed at query time. — [Sourcegraph blog](https://sourcegraph.com/blog/keeping-it-boring-and-relevant-with-bm25f)
- LocAgent's BM25 over entity IDs (Q2) is the agent-side confirmation: lexical ranking on qualified names is the backbone. — [arXiv 2503.09089v2](https://arxiv.org/html/2503.09089v2)
- LocAgent's best embedding-only baseline (CodeRankEmbed) is far behind agentic plus BM25 on SWE-bench Lite File@1 (52.55 vs 77.74) but competitive on Loc-Bench File@10 (80.89 vs 86.07). Dense retrieval alone is not enough. — [arXiv 2503.09089v2](https://arxiv.org/html/2503.09089v2)

### Inferences
- **Application H (low effort): score with BM25F.** Fields: symbol name (TF +5), file path (TF +5), signature, docstring, body (TF +1). Use one combined length normalization, not a sum of per-field scores. Then add priors: `score = bm25f + α·log(symbol_PPR) + β·recency(git) + γ·cochange_with_context`. Tune α, β, γ on a small eval set (Sourcegraph found low sensitivity, so a coarse grid is enough). Apply the same scoring per line to choose which body lines `read`/`outline` show when truncating.
- **Application I (low effort): split identifiers at index time.** Zoekt avoids index-time tokenization because it is a substring engine. fdindex works on symbols, so splitting camelCase, snake_case, and digits at index time (keeping the whole token too) is cheap and lets natural-language task text ("tofu runner preflight") match `TofuRunner.preflight`. Lowercase and lightly stem.
- Learning-to-rank (GitHub Blackbird, Google code search): not reached in this pass. BM25F plus a few hand-tuned priors is likely enough at fdindex's scale before LTR pays off.

### Gaps
- GitHub Blackbird (2023) ranking signals: not fetched within the budget. The GitHub engineering post on "The technology behind GitHub's new code search" is the place to check, and I have no verified ranking details to report.
- No source found that measures git recency or churn as a ranking prior for agent localization specifically.

---

## Q4. Using the edit context: co-change, recent edits, the diff as a query, test↔source links

### Takeaway
Co-change mining is old but validated: Zimmermann et al.'s ROSE (ICSE 2004) put a correct next location in its top 3 suggestions **64%** of the time after one change, though overall recall was low (26% of further files, 15% of entities). For fdindex, co-change is most valuable as a **ranking prior conditioned on the files currently being edited**, not as a stand-alone list. The uncommitted diff is the strongest free query and seed set.

### Cited Findings
- **Zimmermann, Weißgerber, Diehl, Zeller, "Mining Version Histories to Guide Software Changes," ICSE 2004** (extended in TSE 2005). Association-rule mining over CVS transactions (ROSE tool). After an initial change, ROSE predicted **26% of further files** and **15% of further functions/variables** to be changed. The **top three suggestions contained a correct location with likelihood 64%**. A follow-up evaluation over eight projects reported about 15% recall. — [Saarland ICSE 2004 page](https://www.st.cs.uni-saarland.de/papers/icse2004); [Zimmermann thesis](https://thomas-zimmermann.com/publications/files/zimmermann-thesis-2004.pdf); [WSR 2004](https://thomas-zimmermann.com/publications/files/zimmermann-wsr-2004.pdf)
- Aider's x50 multiplier on edges from chat files is the practitioner form of "condition on what the user is touching" (Q1). — [aider/repomap.py](https://raw.githubusercontent.com/Aider-AI/aider/main/aider/repomap.py)
- RepoCoder's iterative retrieval (the draft as the query) is evidence that **the code being written** is a better retrieval query than the original request (>10% over in-file). — [arXiv 2303.12570](https://arxiv.org/abs/2303.12570v3)

### Inferences
- **Application J (low effort, high payoff): a default task context in the daemon.** The daemon can see the worktree diff. Use the changed files as the PPR restart set (Application A), and use identifiers added or removed in the diff hunks as `boost_terms`, for every `map`/`find`/`grep`/`impact` call, unless the agent overrides it. Zero agent effort, and every tool becomes task-aware.
- **Application K (low effort): co-change as a conditional prior.** fdindex already computes co-change partners in `impact`. Use ROSE-style *conditional* confidence `P(B changed | A changed)` with support thresholds, restricted to the files in the diff, as a ranking term (γ in Application H). Expect the top-3 hit rate to matter more than recall, which fits a token-budgeted top-N output. Filter out mass commits (formatting, renames) before mining, as ROSE-style work does.
- **Application L (medium effort): test↔source edges.** Add explicit edges from naming conventions (`FooTests.swift` ↔ `Foo.swift`, as in this repo's `Tests/FlightDeckTests/TofuRunnerTests.swift` ↔ `Sources/FlightDeck/Infra/TofuRunner.swift`), from imports in test targets, and from co-change. `impact` should always list the tests for the changed symbols first. Agents need tests to verify patches, and AutoCodeRover uses test-based fault localization when tests exist.

### Gaps
- No 2022–2026 paper found that measures co-change or diff seeding inside an LLM agent's localization step. The effect size for agents is unmeasured.
- Test↔source linking accuracy (naming vs import vs coverage-based) was not researched within the budget.

---

## Q5. Output design for agents: evidence for token-budgeted, compressed, ranked outputs

### Takeaway
There is direct ablation evidence that **concise, capped, summarized tool output beats both less and more output**. In SWE-agent, summarized search scored 18.0% vs 12.0% for iterative search and 15.7% for no search. A 100-line viewer window scored 18.0% vs 12.7% for the full file and 14.3% for 30 lines. Keeping only the last 5 observations scored 18.0% vs 15.0% for the full history. Anthropic's tool-design guidance agrees: concise/detailed modes, sensible truncation defaults, human-readable IDs, and actionable truncation messages.

### Cited Findings
- **SWE-agent (Yang, Jimenez, Wettig, Lieret, Yao, Narasimhan, Press; NeurIPS 2024; arXiv 2405.15793).** Headline 12.5% pass@1 on full SWE-bench (GPT-4 Turbo). Table 3 ablations, SWE-bench Lite % resolved: **Search**: summarized 18.0, iterative 12.0, none 15.7. **File viewer**: 30 lines 14.3, **100 lines 18.0**, full file 12.7. **Edit**: with linting 18.0, without 15.0, no edit 10.3. **Context**: last-5 observations 18.0, full history 15.0. Design principles: simple actions, compact actions, "informative but concise feedback," guardrails. Search returns **at most 50 results**. Above that, the results are withheld and the agent is told to refine the query. — [arXiv 2405.15793v3 HTML](https://arxiv.org/html/2405.15793v3); [abstract](https://arxiv.org/abs/2405.15793)
- **Anthropic, "Writing effective tools for AI agents — with agents" (2025-09-11).** Offer a `response_format` enum (CONCISE/DETAILED). In their Slack example, detailed was 206 tokens and concise 72. Return semantic names, not UUIDs: resolving IDs to readable text or 0-indexed IDs "improved retrieval precision by reducing hallucinations." Paginate, filter, or truncate with defaults. Claude Code caps tool responses at **25,000 tokens** by default. When truncating, tell the agent how to narrow the query. Output format (XML/JSON/Markdown) affects results and should be tested per agent. — [Anthropic Engineering](https://www.anthropic.com/engineering/writing-tools-for-agents)
- **LocAgent fold/preview/full output** (Q2) and **Aider's elided-body maps** (Q1) are two more working designs that return signatures by default and bodies on demand. — [LocAgent](https://arxiv.org/html/2503.09089v2); [Aider](https://aider.chat/2023/10/22/repomap.html)

### Inferences
- **Application M (low effort): a hard cap plus a refinement hint on every list tool.** When `grep`/`refs`/`calls` exceed a cap (SWE-agent used 50), return the top-N by the scores above, a count of what was dropped, and a hint such as "narrow with `path:` or a more specific name." Do not return a silently truncated tail. SWE-agent's no-search baseline beat its iterative (paged) search, so paging-by-default is worse than ranked and summarized output.
- **Application N (low effort): `read` default window of about 100 lines centered on the target symbol.** Full-file reads did worst in SWE-agent (12.7% vs 18.0%).
- **Application O (low effort): readable, stable IDs.** Use `path:Type.method` qualified IDs (LocAgent style) in all outputs, and accept them as input to every tool, so the agent can chain `find` → `calls` → `read` without copying opaque handles.
- **Application P (low effort): `detail` parameter.** Signatures only, signature plus doc, or body, chosen automatically from hit count (Application E) and overridable by the agent.
- Ordering inside a budget: put the highest-ranked items first. Truncation removes the tail, so rank order is the relevance order the agent sees.

### Gaps
- The SWE-agent ablations are GPT-4 Turbo on Lite (2024). The size of these effects on current frontier models is not re-measured in what I found.
- No controlled study found that compares signature-only maps vs full-body context at equal token budgets for agent resolve rate. Aider reports no benchmark for its repo map.
- "Lost in the Middle" (Liu et al., TACL 2024, arXiv 2307.03172) on position effects in long contexts was not fetched this session, so it is listed here, not cited.

---

## Q6. Prioritized application list for fdindex (payoff per effort, low-hanging fruit first)

### Takeaway
Do these first, in order, all cheap: (1) BM25 over split, fully qualified symbol IDs as a fallback tier in `find`/`grep` (strongest ablation evidence, about 13–19 pp File@5 in LocAgent). (2) Personalized PageRank seeded from the diff, open files, and boosts, with Aider's edge multipliers. (3) Capped, summarized, adaptive-verbosity outputs with refinement hints (SWE-agent +6 pp vs paged search). Then BM25F with graph, git, and co-change priors, then test↔source edges. Learned rerankers come last.

### Cited Findings
- BM25 entity-index ablation: −13.1 pp File@5 without BM25, −19.3 pp without entity search. — [LocAgent](https://arxiv.org/html/2503.09089v2)
- Aider personalization constants (x10 mentioned, x50 chat-file edges, sqrt refs). — [aider/repomap.py](https://raw.githubusercontent.com/Aider-AI/aider/main/aider/repomap.py)
- Summarized vs iterative search 18.0 vs 12.0. 100-line viewer 18.0 vs full file 12.7. — [SWE-agent](https://arxiv.org/html/2405.15793v3)
- BM25F symbol/filename TF+5 gave about 20% improvement on all metrics. — [Sourcegraph](https://sourcegraph.com/blog/keeping-it-boring-and-relevant-with-bm25f)
- Graph neighborhood context: +2.34 pp resolve, +5.6 pp file localization (Agentless+RepoGraph). — [RepoGraph](https://arxiv.org/pdf/2410.14684)
- Co-change top-3 correct 64%. — [Zimmermann ICSE 2004](https://www.st.cs.uni-saarland.de/papers/icse2004)
- Trained retrieve-and-rerank Func@10 88.69 (vendor-reported). — [SweRank](https://github.com/SalesforceAIResearch/SweRank)

### Inferences

| # | Change | Tools affected | Evidence | Expected payoff | Effort |
|---|---|---|---|---|---|
| 1 | Tiered lookup: exact qualified ID, short name, **BM25 on camel/snake-split qualified IDs**, body-chunk fallback mapped to symbol | find, grep | LocAgent ablation | High: fewer empty or zero-hit searches from natural-language terms | Low (FTS index over symbol IDs) |
| 2 | **Personalized PageRank**: restart vector = diff files + opened/edited files + boost_files + definers of boost_terms; Aider edge weights; rank (file, symbol) pairs | map, and as a prior everywhere | Aider (practitioner), RepoGraph/LocAgent (graph helps) | High: task-specific maps without the agent passing boosts | Low (about 1 day) |
| 3 | Default task context from the worktree diff (files as seeds, hunk identifiers as terms) | all | Aider, RepoCoder | High, and free for agents | Low |
| 4 | Cap (about 50) + ranked truncation + "N more, narrow with …" hint; adaptive fold/preview/full; ~100-line read window; qualified readable IDs | grep, refs, calls, find, read | SWE-agent Table 3, Anthropic guide, LocAgent | Medium–high: less context waste, fewer wrong turns | Low |
| 5 | BM25F scoring (name/path TF+5) + α·symbol-PPR + β·recency + γ·conditional co-change | find, grep, map | Sourcegraph (+20%), Zimmermann | Medium | Medium (needs a small eval set to tune) |
| 6 | Test↔source edges; `impact` lists the affected tests first | impact, refs | AutoCodeRover (test-aware), agent verification need | Medium | Medium |
| 7 | Hierarchical `localize` (files, then symbols, then lines) under one budget | new or map | Agentless | Medium | Medium |
| 8 | k-hop ego-graph ordering of calls/refs by PPR | calls, refs, impact | RepoGraph, LocAgent TraverseGraph ablation | Low–medium (about +2 pp) | Medium |
| 9 | Learned retriever/reranker (SweRank-style) | find, grep | SweRank | High accuracy, high runtime cost | High |

- Before any of this, build a small offline eval: (task text, diff) → gold files/symbols, taken from this repo's own git history (commit message as task, touched symbols as gold). Then report Acc@k per change. The user's perf rule (measure before claiming) applies to relevance work too.

### Gaps
- None of the payoff estimates are measured on fdindex. They transfer results from Python-heavy SWE-bench to a Swift/TypeScript codebase, and language effects are unknown.
- Not covered within the budget: GitHub Blackbird ranking, Google code search ranking, CodexGraph, GraphCoder, RepoHyper, CodeRAG, CoSIL, OpenHands' localization ablations, Moatless Tools internals.
