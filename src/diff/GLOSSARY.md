# Diff

The parsed, renderable model of a set of changes. Turns unified diff text (plus full file
blobs) from a DiffSource into the Line model that both anchoring and rendering depend on.

## Language

**DiffSource**:
The seam that reads unified diff text through `DiffSource.read`. A Bitbucket adapter supplies a RawDiff. A Git adapter supplies the diff between two Refs. Both feed the same parser. DiffSource is not a tagged union.
_Avoid_: provider, backend, origin.

**Diff**:
The complete set of changed Files from one DiffSource. The aggregate the whole UI reads from.
_Avoid_: changeset, patch.

**File**:
One changed path within a Diff, carrying distinct old/new paths, its change status (added / modified / removed / renamed), and its Hunks. Old-side Anchors match the old path and new-side Anchors match the new path; the displayed path is the surviving side, or the old path for a removed File. Full old/new file text is fetched lazily and held in a Session-side table index-aligned with the Files.
_Avoid_: buffer (that's the render-side term), document, blob.

**File Content Status**:
The per-side state of File content: `text`, `binary`, or `unavailable`, with optional byte size. A RawDiff binary stub marks the File binary; invalid UTF-8 makes only the affected side unavailable. Binary and unavailable content is not fetched, Highlighted, or an Anchor target.
_Avoid_: blob status, file type.

**Hunk**:
A contiguous region of change plus its surrounding context lines, as delimited by Bitbucket's diff. Carries the old/new starting line numbers.
_Avoid_: chunk, block, section.

**Line**:
A single row of the model: `{ old_no, new_no, kind, text, in_hunk }`. A changed Line has one side. Hunk context has both sides. Full-content context can have only the selected side when the other side does not exist. `in_hunk` is true for a Line from the fetched diff (a Hunk line) and false for a `context` line synthesized from the file blob to fill the gaps in the WholeFile view — **only Hunk lines are Anchor targets**, so a blob-sourced line never captures a comment or Draft.
_Avoid_: row (that's a screen coordinate).

**Status Placeholder**:
A Presentation row for binary or unavailable File content. It shows the side status and known byte size, but is not a Hunk Line and cannot receive an Anchor, Selection, Fold, or Highlighting.
_Avoid_: error row, binary line.

**LineKind**:
What happened to a Line: `context` (unchanged Hunk content or full-content gap), `added` (green), or `removed` (red). Hunk context is present on both sides. A full-content gap can exist only on the selected side.
_Avoid_: unchanged (use `context`), insert/delete, type.

**IntraLineSegment**:
A run of characters within a changed Line, represented by `intraline.Segment`. Its `emphasis` flag selects the emphasized background. A local word-level diff over adjacent removed and added pairs computes the segments. The segments never affect anchoring.
_Avoid_: token (that's a highlighting term), span (that's a highlight capture), word.

**Fold**:
A collapsed run of far-from-change `context` Lines in `Scope.changes`, shown as an expandable marker. Expansion reveals loaded lines. It never fetches them again.
_Avoid_: collapse, gap, hidden region.

**Buffer**:
The flattened, ordered rows the DiffPane walks. By default it projects the whole Diff — every File in one continuous scroll — but the **isolate** view (`only_file`) projects exactly one File: its header, hunks, folds, intra-line segments, and anchored threads/drafts, and nothing PR-level. The single-File projection is the canonical review unit; the all-files scroll is a navigation convenience. Lives in the buffer-scoped arena and is rebuilt on any view change or PR switch.
_Avoid_: file (that's the domain entity), view, page.

**Layout**:
How a Buffer is arranged on screen. `Layout.unified` has one column, with removed Lines above added Lines. `Layout.side_by_side` has the old side on the left and the new side on the right. Layout and Scope are independent axes.
_Avoid_: mode, split, inline.

**Scope**:
How much of a File a Buffer shows. `Scope.changes` shows Hunks and context with Folds. `Scope.fetched` shows every fetched Line without Folds. `Scope.whole` shows the full File content with the Hunks inserted. Whole scope falls back to fetched content until the blob loads.
_Avoid_: view mode, filter, range.
