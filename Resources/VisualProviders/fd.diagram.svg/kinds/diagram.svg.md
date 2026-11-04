# Hand-written SVG

Draw the picture yourself as one SVG file, `diagram.svg`. Use it when no Mermaid kind fits: a rough screen layout, a timeline, a map of where things live.

- One `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 W H">` root, about 760 wide; set `width` and `height` to the viewBox size.
- Plain shapes and text only: `rect`, `circle`, `line`, `path`, `text`, `g`. A white or transparent background, dark text, at most three accent colours.
- System fonts only (`font-family="-apple-system, system-ui, sans-serif"`). No `@import`, no web fonts.
- No `<script>`, no `<foreignObject>`, no `<image>`, no `href` to anything: the file is shown as a picture, and anything that reaches outside the folder is refused.
- Give each meaningful group an `id`, so a comment can name it.
- Write `visual.json` beside it: `{"title": "<short title>", "caption": "<one line or null>", "states": []}`.
