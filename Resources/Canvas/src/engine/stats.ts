/**
 * Work counters, read by the performance tests. They count units of whole-document work (a reduce, a validateDocument,
 * a node whose canonical encoding was computed), so a test can assert that an edit costs in proportion to what it
 * changed without depending on a clock.
 */
export const perfStats = { reduce: 0, validateDocument: 0, scopeNodesEncoded: 0 };
export function resetPerfStats() { perfStats.reduce = 0; perfStats.validateDocument = 0; perfStats.scopeNodesEncoded = 0; }
