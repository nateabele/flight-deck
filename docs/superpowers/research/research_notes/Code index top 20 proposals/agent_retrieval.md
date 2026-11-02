# Repository-level context retrieval and fault localization for LLM coding agents (2024–2026), applied to fdindex

Scope note: these notes add to `reports/Code index research leads.md`, which already covers RepoCoder, RepoGraph, LocAgent, Agentless, AutoCodeRover, SWE-agent ACI, SweRank, Aider repo-map and Anthropic's tool-writing post. Numbers marked "abstract-only" come from the arXiv abstract page, not from the paper's tables. All fdindex payoffs are estimates. None was measured on fdindex.

## 1. Graph-based and structure-aware retrieval for agents: which signals and tool designs gave measured gains?

### Takeaway
The measured gains come from three things. The first is *iterative, call-graph-guided expansion* from a seed set: drilling down file → function along call edges is CoSIL's largest ablation (−27.8% relative without iterative search). The second is *ranking search results by graph distance to the current suspect locations* (OrcaLoca's distance-aware pruning, about −4 pp without it). The third is *linking issues, PRs and commits to code entities* (KGCompass: 89.7% of its localized bugs had no explicit location hint). Agent-written graph queries (CodexGraph) have no published numbers that beat simpler tools.

### Cited Findings
- **CoSIL** — Jiang, Ren, Yan, Jiang, Li, Liu, "Issue Localization via LLM-Driven Iterative Code Graph Searching", arXiv 2503.22424. Accepted at ASE 2025 (peer-reviewed). It needs no training and no index. It builds a module call graph for file-level exploration, expands it into a function call graph for iterative function-level search, and uses an LLM "pruner" that returns keep or drop per node. A dropped node's neighbours are not expanded. — [arXiv abs](https://arxiv.org/abs/2503.22424), [HTML v3](https://arxiv.org/html/2503.22424v3)
  - Function-level Top-1/Top-5 with Qwen2.5-Coder-32B: Lite 0.433/0.580 and Verified 0.446/0.650. Baselines on Lite: Agentless-FL 0.247/0.427, OrcaLoca 0.217/0.447, LocAgent 0.103/0.447. — [HTML v3](https://arxiv.org/html/2503.22424v3)
  - Ablation (Lite, 32B, Top-1): w/o iterative search 0.320 (−27.8%), w/o module call graph 0.383 (−11.5%), w/o reflective alignment 0.390 (−9.9%), w/o pruning 0.413 (−4.6%). — [HTML v3](https://arxiv.org/html/2503.22424v3)
  - Cost: about 0.07M tokens per instance with DeepSeek-V3 ($0.022) and 0.12–0.14M with GPT-4o ($0.30–0.34). — [HTML v3](https://arxiv.org/html/2503.22424v3)
  - Plugging CoSIL into Agentless raises the resolve rate by 2.98 points to 30.5%. — [arXiv abs](https://arxiv.org/abs/2503.22424)
  - Tools exposed: `search_class_node`, `search_class_function_node`, `search_file_function_node`, `exit`. Each returns a node's code. The call graph steers which nodes are reachable and is not exposed as a tool. — [HTML v3](https://arxiv.org/html/2503.22424v3)
- **OrcaLoca** — Yu, Zhang, Zhao, Huang, Yao, Ding, Zhao, "OrcaLoca: An LLM Agent Framework for Software Issue Localization", ICML 2025, PMLR 267:73416–73436 (peer-reviewed), arXiv 2502.00350. It combines priority-queue scheduling of agent actions, action decomposition with relevance scoring, and distance-aware context pruning. — [arXiv abs](https://arxiv.org/abs/2502.00350)
  - On SWE-bench Lite: function match 65.33% and file match 83.33%. Comparisons: Agentless-1.5 58.67/78.67, AutoCodeRover-v2 57.00/77.67, SWE-agent (Claude 3.5 Sonnet) 51.67/71.67, RepoGraph 47.67/70.33. Resolved 41.00% (123/300) with Agentless-1.5's repair stage, +6.33 pp over Agentless-1.5. — [HTML v2](https://arxiv.org/html/2502.00350v2)
  - Distance-aware pruning: for each search result, compute the average shortest-path distance on the code graph to the current suspect locations (min of the forward and reverse directed paths), then keep the top-k closest, with a window of 12. — [HTML v2](https://arxiv.org/html/2502.00350v2)
  - Ablation (function match, run on the 93-instance "SWE-bench Common" subset, not full Lite): full 76.34%, w/o priority scheduling 73.12%, w/o file/class decomposition 72.04%, w/o disambiguation decomposition 70.97%, w/o context pruning 72.04%. — [HTML v2](https://arxiv.org/html/2502.00350v2)
  - Tools: `search_file_contents`, `search_class`, `search_method_in_class`, `search_callable`, `search_source_code`. Cost about $0.87 per instance for search and $0.90 for editing (Claude 3.5 Sonnet). — [HTML v2](https://arxiv.org/html/2502.00350v2)
  - Note the conflict: with open Qwen models, CoSIL's paper measures OrcaLoca at only 0.217 Top-1 on Lite. That suggests OrcaLoca's design depends on a strong model. — [CoSIL HTML](https://arxiv.org/html/2503.22424v3)
- **KGCompass** — Yang, Ren, Jin, Liu, Liu, Le, Tian, "Enhancing repository-level software repair via repository-aware knowledge graphs", arXiv 2503.21710 (v3, Oct 2025; no peer-reviewed venue listed). It builds a knowledge graph that links issues and PRs to files, classes and functions, narrows each issue to about 20 candidate functions, and feeds entity paths from the graph to the LLM. — [arXiv abs](https://arxiv.org/abs/2503.21710)
  - SWE-bench Lite: 58.3% resolved, 56.0% function-level localization, about $0.20 per repair. 89.7% of the bugs it localized had no explicit location in the issue and were reached only by multi-hop traversal. Relative resolve gains over pure-LLM baselines: +50.8% (Claude-4 Sonnet), +30.2% (Claude-3.5 Sonnet), +115.7% (DeepSeek-V3), +156.4% (Qwen2.5 Max). — [arXiv abs](https://arxiv.org/abs/2503.21710) (abstract-only)
- **LingmaAgent** (formerly RepoUnderstander) — Ma, Yang, Cao, Li, Huang, Li, "Alibaba LingmaAgent: Improving Automated Issue Resolution via Comprehensive Repository Exploration", arXiv 2406.01422 (v2 Mar 2025; no venue listed). It condenses the repo top-down into a knowledge graph, uses MCTS to explore it, and summarizes before planning. It reports +18.5% relative over SWE-agent on Lite and 16.9% of Alibaba in-house issues resolved automatically (43.3% with manual help). Deployed in TONGYI Lingma. — [arXiv abs](https://arxiv.org/abs/2406.01422) (abstract-only; ablations not seen)
- **CodexGraph** — Liu, Lan, Hu, Liu, Zhang, Wang, Shieh, Zhou, arXiv 2408.03910 (v3 July 2026, marked "work in progress"; no venue listed). The agent writes and runs queries against a graph database with a unified schema. The abstract claims only "competitive performance" on CrossCodeEval, SWE-bench and EvoCodeBench and gives no numbers. — [arXiv abs](https://arxiv.org/abs/2408.03910)
- **RepoScope** (arXiv 2507.14791; no venue confirmed). It retrieves four views (callers, potential callees/call chains, similar functions, similar code) from a structural-semantic graph. It reports up to +36.35% relative pass@1 on CoderEval and DevEval. In its ablation, removing similar-function context hurt most in absolute terms (−11.38% with DeepSeek-V3), but caller and call-chain context gave the highest utility *per prompt token*. — [arXiv PDF](https://arxiv.org/pdf/2507.14791) (from search snippet; the exact ablation table was not verified)

### Inferences
- The common pattern in CoSIL, OrcaLoca and KGCompass is *seed → expand along edges → prune by relevance or distance*. fdindex already has the edges (`calls`, `refs`, `deps`, `impact`). It lacks graph-distance ordering relative to a seed set, and a seed set beyond the agent's current query.
- **Application A, `near=` / distance ranking (OrcaLoca).** Add an optional `near: [symbol ids]` parameter to `find`, `grep`, `refs`, `calls` and `impact`. Default it to symbols in the worktree diff plus the last N symbols the agent `read` in this session. Sort hits by min(forward, reverse) shortest-path hops on the call/ref graph (BFS capped at 3–4 hops), and break ties by the existing PageRank. Effort: about 1–2 days, because BFS over the existing graph is cheap. Payoff (est.): OrcaLoca measured about 4 pp function-match from pruning by distance alone. For fdindex the main win is that the right hits survive the token cap.
- **Application B, a call-graph drill-down view (CoSIL).** CoSIL's biggest lever is iterative expansion. Give `calls` a `depth` parameter with a compact, signature-only tree (no bodies) so an agent can expand two levels in one call and then `read` the chosen node. Effort: about 1 day. Payoff: fewer round trips, and it mirrors the measured −27.8% "w/o iterative search" effect. The agent supplies the pruning judgement itself.
- **Application C, linking history to entities (KGCompass).** fdindex knows git history. Index commit messages (and PR titles where they appear in merge commits) against the symbols each commit touched. Then let `find`/`grep` match an issue's text against past commit messages and return the symbols those commits changed, as a "history hit" tier. Effort: about 3–5 days (FTS5 over commit messages plus a commit → symbol join from blob diffs). Payoff (est.): high for "bug in feature X" queries whose words do not appear in code. This is KGCompass's "no explicit hint" class (89.7% of its localized bugs).
- Skip agent-written graph query languages (CodexGraph): there are no published numbers, and they add schema-learning burden for the agent.

### Gaps
- No ablation found for KGCompass's issue↔code links in isolation. The abstract does not separate graph links from path-guided repair.
- MarsCode Agent (arXiv 2409.00899), CodeNav (arXiv 2406.12276), BugCerberus (arXiv 2502.15292), Moatless Tools, GraphCoder and RepoHyper were not fetched in this pass, so their numbers are not reported. Moatless Tools has no paper that I know of.
- LingmaAgent's MCTS ablation and CodexGraph's benchmark numbers were not visible on the abstract pages.
- Every result here is on Python SWE-bench. Transfer to Swift, Elm and TypeScript is untested.

## 2. Context compression and pruning for code: measured token savings vs accuracy

### Takeaway
File reads dominate agent token spend: 76.1% of Claude Sonnet 4.5's tokens on SWE-bench Verified went to reads. Query-conditioned, line-level pruning of read output cut tokens 23–38% while raising resolve rates slightly (+1.2 to +1.4 pp). Generic prompt compressors (LLMLingua-2) and plain RAG *lowered* success in the same comparison. The lesson for fdindex is to let the agent state a focus and return the matching lines plus structure, not to compress blindly.

### Cited Findings
- **SWE-Pruner** — "SWE-Pruner: Self-Adaptive Context Pruning for Coding Agents", arXiv 2601.16746 (Jan 2026, v2 Feb 2026; preprint). Middleware between the agent and file tools. The agent passes an optional `context_focus_question` on file tools. A 0.6B "skimmer" scores tokens, averages the scores per line, and keeps lines above τ = 0.5. Without the parameter, the tool returns full output. — [HTML v2](https://arxiv.org/html/2601.16746v2)
  - Token share: reads are 76.1% of tokens for Claude Sonnet 4.5 on SWE-bench Verified (execution 12.1%, edits 11.8%) and 67.5% for GLM-4.6. — [HTML v2](https://arxiv.org/html/2601.16746v2)
  - SWE-bench Verified: −23.1% tokens (Claude Sonnet 4.5) and −38.3% (GLM-4.6). Resolve rate 70.6 → 72.0% (Claude) and 55.4 → 56.6% (GLM). Rounds 51.0 → 41.7 and 49.3 → 36.6. — [HTML v2](https://arxiv.org/html/2601.16746v2)
  - 50-sample comparison: SWE-Pruner 64% success with 0.670M tokens, vanilla 62% with 0.972M, LLM Summarize 56%, LongCodeZip 54%, LLMLingua-2 54%, RAG (UniXCoder) 50%. — [HTML v2](https://arxiv.org/html/2601.16746v2)
  - SWE-QA token reduction: 8.9–19.9% (Claude) and 28.9–54.4% (GLM). The paper's "29–54%" summary does not match its own Claude figures. — [HTML v2](https://arxiv.org/html/2601.16746v2)
- **SWE-Pruner Pro**, arXiv 2607.18213 (preprint). It prunes tool outputs inside the agent model itself. Reported: up to 39% of prompt and completion tokens saved, and +3.8% SWE-bench Verified resolve on one backbone. — [arXiv PDF](https://arxiv.org/pdf/2607.18213), [HF papers](https://huggingface.co/papers/2607.18213) (from search summary; not read in full)
- **LongCodeZip** — Shi, Qian, Zhang, Shen, Gu, arXiv 2510.00446. Accepted at ASE 2025. Two stages: rank function-level chunks by conditional perplexity given the instruction, then pick perplexity-based blocks inside the kept functions under an adaptive budget. Up to 5.6× compression "without degrading task performance" on completion, summarization and QA. — [arXiv abs](https://arxiv.org/abs/2510.00446) (abstract-only). In the agent setting it underperformed SWE-Pruner and the vanilla agent (54% vs 64%/62%). — [SWE-Pruner HTML](https://arxiv.org/html/2601.16746v2)
- **Repoformer** — Wu, Ahmad, Zhang, Ramanathan, Ma, "Repoformer: Selective Retrieval for Repository-Level Code Completion", ICML 2024 (peer-reviewed). It trains the model to decide when retrieval helps and to tolerate noisy retrieved context. Reports state-of-the-art on RepoEval, CrossCodeEval and CrossCodeLongEval, and up to 70% inference speedup online "without harming the performance". — [arXiv abs](https://arxiv.org/abs/2403.10059) (abstract-only)
- **CodeRAG-Bench** (see section 3): top-5 documents was best in most settings, and generators "fail to improve with limited context lengths". — [HTML v2](https://arxiv.org/html/2406.14497v2)

### Inferences
- **Application D, a `focus` parameter on `read`/`grep`/`outline` (SWE-Pruner without the neural model).** Accept `focus: "<question or terms>"`. fdindex can't run a 0.6B model cheaply, but it can approximate one deterministically. Inside the requested range, keep (a) signature and declaration lines, (b) lines that match focus terms with BM25 over split identifiers, (c) lines that reference symbols near the focus symbol in the graph, and (d) ±2 lines of context. Collapse the rest into `… 37 lines elided (L120–L157) …` markers that carry line numbers so the agent can re-read precisely. Effort: about 2–4 days. Payoff (est.): reads are about 70–76% of agent tokens, so a 20–30% cut on reads is roughly a 15–20% cut overall, if the elision does not cost extra rounds. SWE-Pruner measured *fewer* rounds. Gate it on the eval harness, because heuristic pruning may do worse than the learned skimmer. The baselines show that bad pruning (LLMLingua-2, RAG) costs 8–12 pp success.
- Keep the full-output default when `focus` is absent, as SWE-Pruner does. Pruning that the agent did not ask for is the risky case.
- Skip perplexity-based compression (LongCodeZip) in the daemon. It needs a model, and it lost in the agent comparison.
- Repoformer's lesson for a tool server: sometimes no retrieval is best. Don't auto-attach context (for example related callers) to every `read`. Offer it on request.

### Gaps
- No published measurement found for deterministic or structural pruning (signature-only skeletons) against SWE-Pruner in an agent loop. The "repository skeleton" literature was not covered in this pass.
- No 2024–2026 study found that measures "lost in the middle" position effects specifically on code tool output.
- The SWE-Pruner Pro numbers come from a search summary only.

## 3. Retrieval quality studies: which retrieved items matter most?

### Takeaway
Local-repository context dominates every external source (RepoEval with GPT-4o: 62.2 with local repo context vs 32.4 with none, and ≤35.4 with any open-web source). On SWE-bench, retrieval quality is the binding constraint: GPT-4o goes 2.3 → 30.7 with gold files but only reaches 21.7 with the best retriever. BM25 is strong on RepoEval (NDCG@10 93.2) but weak on SWE-bench issue text (43.0 vs 62.7 for SFR-Mistral). Callers and call chains give the most value per token, and similar code gives the most absolute value.

### Cited Findings
- **CodeRAG-Bench** — Wang, Asai, Yu, Xu, Xie, Neubig, Fried, "CodeRAG-Bench: Can Retrieval Augment Code Generation?", arXiv 2406.14497 (v2 Feb 2025). The arXiv page lists no venue; I believe it appeared in Findings of NAACL 2025, but I did not verify that. — [arXiv abs](https://arxiv.org/abs/2406.14497)
  - NDCG@10 retriever comparison: BM25 93.2 on RepoEval vs 43.0 on SWE-bench-Lite. SFR-Mistral 83.8 / 62.7. Jina-v2-code 90.5 / 58.3. Voyage-code 94.3 / 29.1. OpenAI-03 93.0 / 43.3. — [HTML v2](https://arxiv.org/html/2406.14497v2)
  - SWE-bench-Lite with GPT-4o: no retrieval 2.3, BM25 6.7, GIST-large 19.3, Voyage 15.7, OpenAI 21.0, OpenAI+rerank 21.7, gold 30.7. — [HTML v2](https://arxiv.org/html/2406.14497v2)
  - RepoEval sources with GPT-4o: none 32.4, local repo 62.2, program solutions 35.4, tutorials 28.7, docs 27.8, StackOverflow 29.0, GitHub 28.2, local + open 54.2. Adding open sources to local context *hurt* (62.2 → 54.2). — [HTML v2](https://arxiv.org/html/2406.14497v2)
  - Top-5 documents was best in most settings. — [HTML v2](https://arxiv.org/html/2406.14497v2)
  - The text and tables disagree slightly: the text says +27.4 and "21-point", while the tables give +28.4 and +19.4. — [HTML v2](https://arxiv.org/html/2406.14497v2)
- **RepoScope** ablation: similar-function context gives the largest absolute contribution. Caller and call-chain contexts give the highest utility per token. — [arXiv PDF](https://arxiv.org/pdf/2507.14791) (snippet-level)
- **InlineCoder**, arXiv 2601.00376 (Jan 2026). It argues that a function's role is set by its upstream callers and places the target inside its callers and callees. — [arXiv PDF](https://www.arxiv.org/pdf/2601.00376) (snippet only; no numbers seen)
- **"Understanding Code Agent Behaviour: An Empirical Study of Success and Failure Trajectories"**, arXiv 2511.00197 (Oct 2025; preprint). It studies OpenHands, SWE-agent and Prometheus. On Lite, even *failed* trajectories found the right files 72–81% of the time. On Verified, 35–40% of failed trajectories missed the correct files entirely, and they were not shorter than the ones that found them, which suggests long, misdirected exploration. — [alphaXiv overview](https://www.alphaxiv.org/overview/2511.00197) (summary-level)
- **SWE-Explore** (paper 2606.07297; secondary listing only). It scores exploration as a ranked list of code regions within a line budget. Agents are strong at file level and weak at *line-level* recall. — [hyper.ai listing](https://hyper.ai/en/papers/2606.07297) (not verified against the paper)
- **TRAJEVAL**, arXiv 2603.24631. It splits 16,758 trajectories (SWE-bench Verified, PolyBench) into search, read and edit stages for diagnosis. — [arXiv PDF](https://arxiv.org/pdf/2603.24631) (abstract-level)

### Inferences
- Frontier agents find the right *file* most of the time, so fdindex's marginal value sits at **symbol and line precision**, and in **stopping wrong-path exploration early** on hard tasks. This supports focus-pruned reads (D), distance ranking (A) and a "callers of X, signature only" view.
- **Application E, caller-first context in `read`/`outline`.** When the agent reads a function, offer an optional `with: ["callers"]` that appends caller *signatures* plus the one line at each call site (no bodies), capped at about 5 callers ranked by distance or PageRank. This follows RepoScope's per-token finding. Effort: about 1 day. Payoff (est.): moderate. Evidence comes from code generation, not agents.
- BM25 is weak on natural-language issue text (SWE-bench NDCG 43.0) and strong on code-to-code (RepoEval 93.2). So the previous report's BM25 tier will help identifier-like queries more than issue-prose queries. Application C (history-text linking) partly covers the prose gap without embeddings.
- Don't mix external docs into results. Adding open sources to local context cut RepoEval scores by 8 points.

### Gaps
- No 2024–2026 ablation found that isolates *tests* or *recently edited files* as retrieved context for SWE-bench-style agents.
- RepoBench, CrossCodeEval and ExecRepoBench were not fetched in this pass. The NAACL 2025 RepoExec ablation findings were not visible ([ACL Anthology](https://preview.aclanthology.org/new-sigs/2025.findings-naacl.82/)).

## 4. Edit-locality signals: using the worktree diff and edit history to rank

### Takeaway
Learned next-edit models that condition on prior edits predict the next edit *location* with 70.8–85.3% accuracy (CoEdPilot). Industry systems (Zed Zeta2, Sweep next-edit, Mercury Edit 2) all feed recent diffs as context. Evidence that the diff ranks well as a *retrieval prior* for agents is indirect, but consistent.

### Cited Findings
- **CoEdPilot** — Liu, Cai, Lin, Huang, Pei, Jiang, Yang, Dong, Mei, arXiv 2408.01733. DOI 10.1145/3650212.3652142 is an ISSTA 2024 DOI (peer-reviewed; the venue was inferred from the DOI prefix, not stated on the page). After a user edit, a "Subsequent Edit Analysis" ranks relevant project files and per-line edit types, and an "Edit-dependency Analyzer" selects which prior edits to condition on. Trained on 180K+ commits from 471 projects in 5 languages. Edit-location accuracy 70.8–85.3%, content exact match 41.8%, BLEU-4 60.7. — [arXiv abs](https://arxiv.org/abs/2408.01733)
- **Next Edit Prediction** — Lu, Huo, Zhang, Li, Lyu, arXiv 2508.10074 (Aug 2025; preprint). It defines a task that predicts the location and content of the next edit from interaction history, and releases an SFT dataset and benchmark. The abstract gives no numbers. — [arXiv abs](https://arxiv.org/abs/2508.10074)
- Industry practice (not peer-reviewed): Sweep next-edit v2 7B conditions on recent diffs and the cursor in 32k context ([model page](https://featherless.ai/models/sweepai/sweep-next-edit-v2-7B)). Zed's Zeta2 is an edit-prediction model ([AI Engineer Europe 2026 talk](https://www.ai.engineer/talks/phchDt63qAA-we-built-zeta2-training-edit-prediction-model)). Inception's Mercury Edit 2 uses recent edits plus codebase context ([blog](https://inceptionlabs.ai/blog/introducing-mercury-edit-2)).

### Inferences
- **Application F, "edit-dependency" ranking from the diff.** CoEdPilot's dependency analyzer learns which prior edits relate to the next one. The cheap, non-learned analogue in fdindex is to treat symbols changed in the worktree diff as seeds and rank unchanged symbols that *reference a changed symbol whose signature changed* first. Those are the call sites most likely to need the next edit. Expose it as `impact --pending` (or a `next_edits` view): changed-signature symbols → their unedited callers and implementers, ordered by graph distance and co-change confidence. Effort: about 2–3 days (signature diff per symbol from blob facts, then the reverse ref join). Payoff (est.): high for refactors and multi-site edits, which are the "remember every call site" failure mode. No paper measured this exact heuristic.
- This also strengthens the earlier report's personalized-PageRank proposal. The diff is the right restart set, and *signature-changed* symbols deserve more weight than body-only edits.

### Gaps
- No full-text numbers for 2508.10074 (the effect of the edit-history window). GrACE and Coeditor were not fetched. Coeditor (ICLR 2024) is a known diff-conditioned editor, but its numbers are not verified here.
- No agent-setting (SWE-bench) study found that measures the diff as a retrieval prior.

## 5. Tool-interface design evidence for agents (2025–2026)

### Takeaway
The new evidence points the same way as SWE-agent ACI. Clear tool descriptions raise success (median +5.85 pp), but verbose descriptions add steps (+67.46%). Optional, agent-supplied intent parameters (SWE-Pruner's `context_focus_question`) are a proven, low-friction interface pattern. Tools that return small, ranked candidate sets (KGCompass's ~20 functions, OrcaLoca's top-12 window) beat dumping everything.

### Cited Findings
- **"Model Context Protocol (MCP) Tool Descriptions Are Smelly!"** — Hasan, Li et al. (Queen's University), arXiv 2602.14878 (Feb 2026; preprint). It covers 856 tools on 103 MCP servers. 97.1% of descriptions had at least one smell, and 56% failed to state their purpose clearly. Improving descriptions raised task success by a median of 5.85 pp on MCP Universe, but steps increased 67.46% and costs regressed. — [arXiv abs](https://www.arxiv.org/abs/2602.14878) (search summary; not read in full)
- **MCP-AgentBench** (AAAI 2026): 33 servers, 188 tools and 600 queries for MCP-mediated agent evaluation. — [AAAI OJS](https://ojs.aaai.org/index.php/AAAI/article/view/40347)
- **OSWorld-MCP**: the order of tool descriptions in the prompt affected performance. — [review summary](https://www.themoonlight.io/en/review/osworld-mcp-benchmarking-mcp-tool-invocation-in-computer-use-agents) (secondary source)
- SWE-Pruner's optional focus parameter, with full output as the default, raised resolve rate while cutting rounds by about 18–26%. — [HTML v2](https://arxiv.org/html/2601.16746v2)
- OrcaLoca keeps a 12-entry context window ranked by graph distance. CoSIL's per-node keep/drop gates neighbour expansion. KGCompass narrows to about 20 candidates. — [OrcaLoca HTML](https://arxiv.org/html/2502.00350v2), [CoSIL HTML](https://arxiv.org/html/2503.22424v3), [KGCompass abs](https://arxiv.org/abs/2503.21710)

### Inferences
- **Application G, a tool-description audit.** Rewrite each fdindex tool description to state its purpose, when to use it instead of a sibling tool (`find` vs `grep` vs `refs`), and its parameter semantics. Keep descriptions short, because longer descriptions added steps. Effort: hours. Payoff (est.): the median +5.85 pp came from generic MCP servers. For fdindex, the main win is correct tool choice among overlapping tools.
- Every new ranking or pruning feature (A, D, E) should be an *optional parameter with a sane default*, following SWE-Pruner, not a mode change.

### Ranked applications for fdindex (payoff/effort; all payoffs estimated)

| # | Application | Evidence | Effort | Est. payoff |
|---|---|---|---|---|
| 1 | G: tool-description audit (purpose, when-to-use vs sibling tools, terse) | MCP smells: +5.85 pp median success, but +67% steps when verbose ([2602.14878](https://www.arxiv.org/abs/2602.14878)) | Hours | Medium |
| 2 | A: `near=` graph-distance ranking (default seeds = diff + recent reads) on find/grep/refs/calls/impact | OrcaLoca: about 4 pp function match from distance pruning; 65.33% FM on Lite ([2502.00350](https://arxiv.org/html/2502.00350v2)) | 1–2 days | Medium–high |
| 3 | B: `calls depth=k` signature-only tree | CoSIL: −27.8% Top-1 without iterative call-graph search ([2503.22424](https://arxiv.org/html/2503.22424v3)) | ~1 day | Medium |
| 4 | F: `impact --pending`, unedited callers of signature-changed diff symbols | CoEdPilot location accuracy 70.8–85.3% from prior edits ([2408.01733](https://arxiv.org/abs/2408.01733)); heuristic itself unmeasured | 2–3 days | High for refactors |
| 5 | D: `focus=` deterministic line pruning of read/grep with elision markers | SWE-Pruner: reads = 76% of tokens; −23 to −38% tokens, +1.2 to +1.4 pp resolve ([2601.16746](https://arxiv.org/html/2601.16746v2)) | 2–4 days | High if the heuristic holds; gate on eval |
| 6 | E: `with=callers` signature + call-site lines | RepoScope: callers/call chains give the best utility per token ([2507.14791](https://arxiv.org/pdf/2507.14791)) | ~1 day | Medium |
| 7 | C: commit-message ↔ symbol "history hit" tier | KGCompass: 58.3% Lite, 89.7% of localized bugs found only via multi-hop links ([2503.21710](https://arxiv.org/abs/2503.21710)) | 3–5 days | Medium–high for prose queries |
| — | Skip: agent-written graph queries (CodexGraph), perplexity compression (LongCodeZip), learned skimmers in the daemon | No numbers, or lost in the agent setting | — | — |

### Gaps
- No 2025–2026 controlled study found on pagination, error-message wording or output *format* (JSON vs text) for code tools specifically, beyond the SWE-agent ACI results that the earlier report already covers.
- The MCP smells numbers come from a search summary. The per-smell effects were not read.
