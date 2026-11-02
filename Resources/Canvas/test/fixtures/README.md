# Canvas protocol v1 fixtures

Task 1 production contracts; the Task 0 spike is independent. Native tests decode
`native-append-v1.json` and `native-recovery-v1.json` as transport envelopes with
opaque JSON bodies. Pending bodies deliberately have no `seq`; storage assigns it.
`requestHash` covers only the original `command`, never lease, expectedSeq, derived
revision, events or snapshots. No Swift semantic decoding is required.

## FD-C14N-1 canonical bytes

SHA-256 (lowercase 64 hex) of the following ASCII encoding, without whitespace,
BOM, newline, separators beyond those specified, or JSON quoting:

- null: `n`; false: `f`; true: `t`.
- finite number: `d` followed by exactly 16 lowercase hex digits of its IEEE-754
  binary64 representation, most significant byte first. Normalize negative zero
  to positive zero. Reject NaN/infinities. Parse JSON numbers as binary64, including
  integer tokens; native must distinguish booleans from NSNumber doubles.
- string: `s`, decimal UTF-16 code-unit count (no leading zeros), `:`, then each
  code unit as exactly four lowercase hex digits, in original order. No Unicode
  normalization. Surrogate pairs are two units; lone surrogates are preserved.
  JSON escape spelling has no significance after decoding. No escape sequences
  are emitted in canonical bytes; quotes/backslashes/control units are hex too.
- array: `a`, decimal element count, `:`, then encodings in array order.
- object: `o`, decimal own-key count, `:`, then encoded key and encoded value for
  each key. Sort keys lexicographically by unsigned UTF-16 code units (shorter
  prefix first), **not** locale, UTF-8, Unicode scalar order or Foundation sortedKeys.
  Only JSON objects/arrays/scalars are supported; reject undefined and nonfinite
  values. Incoming JSON should reject duplicate object member names before decoding.

`canonical-v1.json` was generated independently using Python struct.pack('>d'),
UTF-16BE with surrogatepass, and hashlib.sha256. TS tests compare exact canonical
bytes, the TS digest and Node crypto's digest. It covers non-ASCII keys whose
UTF-16 and scalar ordering differ, combining text, escaping, lone surrogates,
subnormal/max finite doubles, exponents, negative zero, and nested values. Swift
should consume the same vectors rather than using JSONSerialization as a printer.

## Semantic choices

DocumentState adds required `tombstones: string[]` to the shared minimal shape.
Remove tombstones every descendant; move keeps identity; ordinary insert never
resurrects an ID. Restore-specific resurrection belongs to Task 5. Insert adds one
leaf; batches can then add children. Removing/moving the command scope requires
its parent scope because it changes placement outside the selected subtree.
Text nodes use type `text`, exactly `{ text: string }` props, and no children.

Resource/action references are explicit versioned schema types. Their registration
and dependency resolution are not automatic interpretations of arbitrary props;
resource registries and missing-version resolution belong to subsequent tasks.
Versioned semantic records carry schemaVersion, engineVersion, kind and value.
Event kinds currently implemented are mutation, feedback, checkpoint, resource,
action and diagnostic; later task-specific kinds must extend the discriminated
runtime union rather than bypass it with arbitrary payloads. Replay retains all
non-design events without external effects. Resource/action registration is
non-design journal metadata; using it in a node requires an authored mutation.

`replay` accepts an optional snapshot sequence and native identity; full replay
starts at zero. It validates the contiguous tail and its event IDs; persisted
request deduplication across snapshots is the Task 2 recovery index. The returned
revision ancestry is separate from checkpoint grouping and scoped lineage.
Engine/resource versions are explicit in snapshot and resource records; migration
and durable publication are Task 2 responsibilities. No host calls occur here.

## Lossless prototype-named keys (R1)

All JSON own string keys remain supported, including `__proto__`, `constructor`,
`prototype`, `toString`, `hasOwnProperty`, and empty keys. Runtime record parsing
clones each value and defines own data properties; it never assigns keys through
prototype setters or drops them. Node IDs may also use these names (except empty
IDs, which remain invalid). Node lookup checks ownership rather than inheritance.
The `prototype-names` canonical vector is independently encoded and hashed in
Python. Both native envelope fixtures now contain that value in props, plus a
node insert with ID `__proto__`, so native transport tests exercise these keys as
opaque JSON. Canonical scheme/version and existing vectors have not changed.
