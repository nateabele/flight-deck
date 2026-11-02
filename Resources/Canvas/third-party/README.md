# Canvas runtime CSS provenance

Puppertino is the framework-neutral foundation, pinned at
`71faf544f9815355d525c77d4af7f1ae32d5ce3c` (MIT, Edgar Pérez). The two imported CSS
files are byte-identical extracts from Task0's archived source. See
`Puppertino/provenance.json` for hashes and `Puppertino/LICENSE` for the retained notice.
Owned overrides implement the explicit macOS 15 and 26 profiles.

Task0 measured MacVue 0.1.0 regular Button at 24px, matching current macOS26 but
4px taller than macOS15's 20px alignment rectangle. Its mini font is 10px versus
native's requested/actual 9px in both probes. That is insufficient evidence to
replace the baseline or ship Vue. MacVue is comparison-only; its archive and MIT
notice stay in `spike/vendor`, and it is absent from the production dependency graph.

The imported CSS uses local system font names and original inline geometric CSS
masks; no Apple fonts, SF Symbol font/image files, upstream JS, or external asset
files are copied. MIT notices for Puppertino and the actual runtime dependencies
(zod and @noble/hashes) ship in production/NOTICES.txt. No font license is inferred
from an upstream repository's software license.
