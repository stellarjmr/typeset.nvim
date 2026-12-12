# typeset.nvim

Edit Markdown and LaTeX on a typeset page, inside terminal Neovim.

Headings, paragraphs, formulas, tables and figures are shown typeset in place
of their source, in the terminal's own font and size, filling the window and
justified like a word processor page. Enter insert mode on a block and its
source comes back; leave insert mode and it is typeset again. The file on disk
is never changed by the view.

## How it works

1. The buffer is split into blocks (heading, paragraph, formula, table, figure, list item).
2. `pandoc` converts the source to Typst.
3. `typst` renders every block to a PNG that is exactly as wide as the window's
   text area and a whole number of terminal rows tall.
4. The PNG is sent to the terminal with the kitty graphics protocol and placed
   into the buffer with Unicode placeholders, over the hidden source lines.

Only changed blocks are rendered again; pages are cached, and only the images
near the window are kept in the terminal.

## Requirements

- Neovim 0.11 or newer (developed on 0.13)
- A terminal with the kitty graphics protocol and Unicode placeholders (Ghostty, kitty)
- [`pandoc`](https://pandoc.org) and [`typst`](https://typst.app) (0.12 or newer) on `PATH`

Developed and tested on macOS with Ghostty. The terminal's font is read from
Ghostty's configuration; in kitty, name it yourself with the `font` option,
otherwise a built-in monospace font is used at the terminal's size.

## Install

With lazy.nvim:

```lua
{
  "stellarjmr/typeset.nvim",
  ft = { "markdown", "tex", "plaintex" },
  cmd = "Typeset",
  keys = {
    { "<leader>tw", "<cmd>Typeset toggle<cr>", desc = "Typeset page view (this buffer)" },
    { "<leader>tm", "<cmd>Typeset mode<cr>", desc = "Typeset: full / hybrid" },
  },
  opts = { keys = false },
}
```

A Markdown or LaTeX file opens as a page by default. `<leader>tw` turns the
page off (or on again) for the buffer, and a buffer turned off by hand stays
off. Set `auto = false` to open files as source and show the page only on
request.

Try it on `demo/demo.md` or `demo/demo.tex`.

## Use

| Command | Effect |
|:--|:--|
| `:Typeset` / `:Typeset on` / `:Typeset off` | toggle, turn on, turn off the page view for the buffer |
| `:Typeset auto` | turn automatic page view on / off for this session |
| `:Typeset mode` (`full`, `hybrid`) | every block typeset, or plain prose left as terminal text |
| `:Typeset errors` | why a block stayed as source |

In the page view, in normal mode:

| Key | Effect |
|:--|:--|
| `j` / `k` | step over a typeset block as one line |
| `i`, `a`, `A`, ... | open the block's source; `Esc` typesets it again |
| `<CR>` | keep the block open as source for normal-mode edits; again to close |
| `dd`, `yy`, `p`, `P` | act on the whole block |
| `o`, `O` | start a new block after / before this one |

While a formula, table or figure is open, its typeset result is shown under the source.

### Selecting and copying

A position inside an image means nothing, so in visual mode (`v`, `V`) a
typeset block is always taken whole. `j` / `k` extend the selection block by
block, and the selected blocks are shown with the selection background.

| Key (visual mode) | Effect |
|:--|:--|
| `y` | copy as plain text, the way it reads on the page: no markup, one line per paragraph, formulas spelled with Unicode (`V(r) = 4ε[(σ/r)¹² − (σ/r)⁶]`), citations as `[key]` |
| `Y` | copy the source of the selected blocks |
| `d`, `x` | delete the selected blocks |

A selection with no typeset block in it (inside an open block, or in a code
block) behaves as usual. In normal mode `yy` copies a block's source, so that
`p` can put it elsewhere in the document.

### Typing in a paragraph

A paragraph opened for typing keeps the look of the page: its source runs
across the whole width with both edges straight, instead of falling back to
the narrow, ragged lines of a hard-wrapped file.

Neovim cannot widen hard-wrapped lines by decoration alone, so while the
paragraph is open its lines are joined in the buffer, and when it closes every
line break is put back where it was:

- lines you did not touch come back byte for byte, and a visit without edits
  leaves the buffer unmodified;
- a line that grew well past the paragraph's own width is wrapped;
- the whole visit is one undo step, and a save always writes the split lines.

Only plain prose is joined. A paragraph with a LaTeX comment, `\\`, an
environment or display math, and Markdown hard breaks, lists and tables are
left exactly as they are. Set `reflow = false` to turn this off.

Format-on-save is switched off for a buffer while its page is shown
(`b:autoformat` for LazyVim, `b:disable_autoformat` for the usual conform.nvim
setup), because a formatter would re-wrap the source the view lays out itself.
Set `disable_autoformat = false` to keep it.

## Configure

```lua
require("typeset").setup({
  auto = true,            -- open Markdown / LaTeX files as a page
  auto_max_lines = 10000, -- longer files are not opened as a page on their own
  mode = "full",          -- "full" | "hybrid"
  reveal = "insert",      -- "insert": source only while typing; "cursor": when the cursor rests on a block
  reflow = true,          -- typing in a paragraph: source across the page width, justified
  disable_autoformat = true, -- no format-on-save while the page is shown
  width = nil,            -- nil: fill the window; or the widest page in cells
  justify = true,
  font = nil,             -- nil: the terminal's font (read from Ghostty); or { "Family", ... }
  font_size = nil,        -- nil: the terminal's size; or pixels
  weight = nil,           -- nil: the terminal's weight; or 100..900
  fallback_font = { "PingFang SC" },
  math_font = { "New Computer Modern Math" },
  image_width = 0.6,      -- share of the page width a figure takes; nil: the size its source asks for
  image_max_rows = nil,   -- or the tallest a figure may be, in rows
  image_memory = 128,     -- MB of images kept in the terminal
  preamble = nil,         -- extra Typst appended to the built-in style
})
```

## Limits

- LaTeX goes through pandoc, so the view is an approximation of the compiled
  PDF: no equation numbers, `\ref` and `\cite` show as `[key]`, and
  environments pandoc does not know may be incomplete. `\newcommand` macros
  and `\graphicspath` are honoured, and the abstract and `\maketitle` (title
  and authors) are typeset.
- Automatic page view only applies to real files in a supported terminal, not
  to hover windows, pickers, diffs, or sessions over SSH.
- Running inside tmux is untested.
- `render-markdown.nvim` and snacks.nvim's inline images are switched off for
  a buffer while its page is shown; other in-buffer renderers are not.
- Code blocks, HTML and front matter stay as terminal text.
- Figures in formats Typst cannot read (eps, tiff) show a note instead.
- Normal-mode commands other than the ones above act on the unseen first
  source line of a typeset block; open the block first.
- Plain-text formulas are a best effort: common commands become Unicode,
  anything unknown is left as its name.

## License

MIT
