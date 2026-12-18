# Multi-view input in Modelr

Modelr can build a shape from **one image, up to four tagged views, or one image sheet**, with
Hunyuan3D 2.0 Multi-view Turbo running in-process (MLX Swift, see
[Hunyuan3D-Swift `docs/MULTIVIEW.md`](https://github.com/ZimengXiong/Hunyuan3D-Swift/blob/main/docs/MULTIVIEW.md) for the model,
parity numbers and the `hy3d` CLI).

## Input modes

A segmented control above the input pane picks the mode per project:

| mode | input | shape model |
|---|---|---|
| **Single View** | one photo (unchanged behavior) | Small, Large, or MV Turbo (photo = front) |
| **Multi View** | Front / Back / Left / Right slots; any 1 to 4 | MV Turbo, MV Fast or MV Standard |
| **Image Sheet** | one image holding several views | MV Turbo, MV Fast or MV Standard |

* The toolbar's shape island is **model ▾ · quality · ☐ Paint color · Generate**. The model menu
  lists the models this mode can use; installed ones switch at once, missing ones say their size
  and start downloading when picked.
* Each side remembers its own model: switching to Multi View or Image Sheet restores the last
  multi-view model (MV Turbo the first time), and Single View gets its Small/Large choice back.
* **Paint color** (checkbox, off by default): after a successful shape run, paint it with the
  project's paint model. Off means shape only, which is what 3D printing needs. It is disabled
  until a paint model is installed.
* **Multi View:** drop a file or click a slot. The slot menu offers *Replace*, *Move to* (moving
  onto a filled slot swaps the two) and *Remove*. Opaque photos are cut out with Apple Vision, as
  in Single View. Slots show the convention: *Left = the object's front points left in the image*.
* **Image Sheet:** drop the sheet; the layout (2 × 2, 1 × 4, 4 × 1) is guessed from the aspect
  ratio and can be changed. *Detect Labels* reads view words with Apple Vision OCR. Each grid
  cell is drawn over the sheet: drag it to move the crop, drag the corner dot to resize, and pick
  the view under its preview (picking a view that another cell uses swaps them; *Unused* skips the
  cell). Cells without a readable label stay **unassigned** and are flagged: sheets don't share
  one order, so Modelr never assigns them by position. Each crop is then cut out (labels, frame
  lines, margins and background removed, aspect ratio kept).
* Generate runs all assigned views through the real multi-view conditioning (not a collage). The
  status pill shows the stage and elapsed time; when the run ends, a small badge shows total
  time, peak memory, the number of views and whether low-memory mode was on.
* Versions remember their views: restoring a multi-view version reloads its views into Multi View.
  Preview, export (GLB, OBJ, STL, PLY) and paint work as before; paint textures from one reference image, the front view (or the first view in front, left, back, right order when there is no front).

## Model management

Settings → Models has three tabs, each with an installed count: **Single image** (Small, Large),
**Multi-view** and **Paint**. The multi-view tab holds the three official Hunyuan3D-2mv
checkpoints (same 1.1B network, 4.9 GB each, `tencent/Hunyuan3D-2mv` at a pinned revision):

| model | slot | subfolder | sampling | default steps |
|---|---|---|---|---|
| MV Turbo | `shape-mv` | `hunyuan3d-dit-v2-mv-turbo` | consistency, guidance embedded | 5 |
| MV Fast | `shape-mv-fast` | `hunyuan3d-dit-v2-mv-fast` | flow-match, guidance embedded | 30 |
| MV Standard | `shape-mv-std` | `hunyuan3d-dit-v2-mv` | flow-match, classifier-free guidance (2 DiT passes per step) | 30 |

Tencent publishes no smaller ("mini") multi-view checkpoint. Each download checks size and
sha256 and resumes after interruption like the other models; none is in the onboarding bundles,
so existing installs are unchanged. If the selected multi-view model is missing, the Generate
button becomes *Get MV … Model*, starts the download and opens the model manager.

Before downloading, Modelr reuses a local copy when one has the exact size: the other Modelr data
folder, the Hugging Face hub cache (`~/.cache/huggingface/hub`), or folders listed in
`$MODELR_WEIGHTS_SEARCH` (colon separated). The copy is hard-linked (no extra disk) when
possible and still verified by sha256. *Import…* also accepts the repo root or the subfolder.

## Memory (M2, 16 GB)

* Views are encoded one by one; the conditioning for 4 views is only 5480 × 1536 fp16 (17 MB).
* **Low-memory mode** (shape settings: Auto / On / Off) frees the 2.3 GB image encoder after
  conditioning and decodes in smaller chunks. *Auto* turns it on when the run's estimated need
  is more than macOS can hand out at that moment. Measured: 6.56 → 4.28 GB peak, same mesh.
* 8-bit / 4-bit weights quantize one tensor at a time while loading.
* Only one model is resident (EngineArbiter); a different model or memory mode is loaded only
  after the previous one is freed.
* If macOS reports **critical memory pressure** during a run, the run stops cleanly and the error
  says what to change (close apps, Low-memory mode, 8-bit) instead of Modelr being killed.

## Development build (kept apart from an installed Modelr)

The Debug configuration builds **Modelr Dev** (`com.zimeng.Modelr.dev`). It stores its data in
`~/Library/Application Support/Modelr-Dev/` (models + projects), so an installed Modelr app, its
settings and its downloaded models are never touched. `$MODELR_DATA_DIR` overrides the folder.
The engine is vendored under `Packages/` (`Hy3DMLX`, `HunyuanPaintMLX`). To work on it, keep a
Hunyuan3D-Swift checkout next to this repo and run `make vendor-engine` to re-sync `Packages/`.

```sh
make gen            # xcodegen
make build          # Debug → .derived/Build/Products/Debug/Modelr Dev.app
make run            # build + open Modelr Dev
make test           # unit tests (pure core + stores; no GPU)
make cli            # hy3d CLI from ../Hunyuan3D-Swift (xcodebuild, bundles the Metal kernels)
make vendor-engine  # re-sync Packages/ from ../Hunyuan3D-Swift
```

Headless app smoke test of the multi-view flow (real store, runtime, engine and exporter):

```sh
MODELR_UI_SMOKE=1 MODELR_SMOKE_MODEL=multiview MODELR_SMOKE_OUT=/tmp/mv-smoke \
MODELR_SMOKE_IMPORT=<folder containing shape-mv/> \
MODELR_SMOKE_VIEWS=front=f.png,left=l.png,back=b.png \
".derived/Build/Products/Debug/Modelr Dev.app/Contents/MacOS/Modelr Dev"
# or MODELR_SMOKE_SHEET=sheet.png [MODELR_SMOKE_SHEET_ORDER=front,left,back,right]
```

## Code map

| file | role |
|---|---|
| `Sources/Models.swift` | `InputMode`, `ViewSide`, `SheetGrid`, `SheetRegion`; per-project views, sheet regions, low-memory setting; `ShapeModel.multiview` |
| `Sources/ProjectStore.swift` | view and sheet storage, mode switching, staging that snapshots every view, version bookkeeping |
| `Sources/MultiViewInputView.swift` | mode picker, Multi View slots, Image Sheet editor |
| `Sources/SheetSplitter.swift` | app bridge to the engine's `ImageSheet` (grid, OCR, cut-outs) |
| `Sources/ShapeEngine.swift` | multi-view requests, auto low-memory, memory-pressure stop, run report |
| `Sources/Core/ModelCatalog.swift` | `shape-mv` entry (official repo + subfolder), local copy candidates |
| `Sources/Core/DownloadManager.swift` | local-copy reuse, actionable HTTP errors, repo-root import |
| `Sources/Core/AppPaths.swift` | separate data folder for the Dev build |
| `Tests/MultiViewTests.swift` | mode/model rules, view storage, staging and versions, catalog, local reuse |
