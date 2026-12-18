# modelr design

## product

modelr is a native macos app for turning one image, up to four tagged views, or one image sheet into a 3d mesh.

local first. no image uploads. shape and paint run on device through mlx swift.

one project has:

- input mode: single view, multi view, or image sheet
- source image (single view), up to four views (front, left, back, right), or a sheet with its grid and crop regions
- optional mask
- shape mesh versions
- optional painted mesh versions
- export files

main flow:

1. open or drop an image, several views, or a sheet (or try the bundled example)
2. remove or edit the background
3. generate a shape
4. paint the shape if needed (or turn on paint after generate)
5. export glb, obj, stl, 3mf, or ply

## app shape

one main window. swiftui views on the main actor.

AppState holds app state. AppReducer is the only place that changes it.

events go into the reducer. the reducer returns new state plus effects.

effects do downloads, model loading, generation, painting, cancel, and file writes.

engines send progress and results back as events.

main pieces:

- AppState, AppEvent, AppEffect, AppReducer
- ProjectStore for projects and versions
- ModelStore for installed models
- DownloadManager for resumable downloads
- EngineArbiter for one gpu job at a time
- ShapeEngine for shape generation
- PaintEngine for texture generation
- MeshExporter for glb, obj, stl, 3mf, and ply
- ThreeMFExporter for multi-color 3mf: per-triangle colors from the texture, reduced to 4, 8 or 16
- SheetSplitter for image sheets: grid detection and ocr view labels
- MeshDecimator before uv unwrap

## models

two single-image shape models:

- small: hunyuan3d-dit-v2-mini
- large: hunyuan3d-dit-v2-0-turbo

three multi-view shape models (hunyuan3d-2mv, 1-4 views):

- mv turbo: hunyuan3d-dit-v2-mv-turbo, 5 steps, fastest
- mv fast: hunyuan3d-dit-v2-mv-fast, 30 steps, more detail
- mv standard: hunyuan3d-dit-v2-mv, 30 steps with full guidance, best and slowest

each input mode remembers its own model. a project whose model is not installed switches to the last used installed model, else the first installed one.

two paint models:

- small: hunyuan3d-paint-v2-0
- large: hunyuan3d-paintpbr-v2-1

ModelCatalog contains repo ids, revisions, file sizes, and sha256 values.

models download on first use. downloads resume from partial files. completed files get size and hash checks.

one download runs at a time; the rest wait in a queue. cancel works on queued, downloading and paused models and deletes their files: a running transfer is stopped and awaited first, so no partial is written after the delete. installed, verifying and failed models are never touched by cancel.

only one model job owns the gpu. switching from shape to paint releases the other model's weights.

## state and failure rules

job states stay small and visible in the ui:

- idle
- preparing
- waiting for engine
- loading model
- conditioning or rendering
- denoising
- decoding
- meshing or baking
- committing
- cancelling
- failed

every job has a token. stale callbacks get ignored.

cancel removes staged files and returns the project to idle. paint can be cancelled at every stage before committing; shape decoding checks for cancel between chunks. a stage that cannot check (unwrapping, baking, meshing) finishes first, then its result is discarded.

failed jobs show the stage and message. retry starts a new run.

if a model is missing, send the user to model management. no dead-end error dialog.

## storage

app data lives under `~/Library/Application Support/Modelr/`. `MODELR_DATA_DIR` points a build at another folder (tests, smoke runs).

```text
models/
  shape-small/
  shape-large/
  shape-mv/
  shape-mv-fast/
  shape-mv-std/
  paint-small/
  paint-large/
projects.json
projects/<uuid>/
```

projects save source images, masks, meshes, textures, and version metadata.

writes use temp files plus atomic rename. corrupt project indexes get backed up and rebuilt from project folders.

## ui

toolbar groups, left to right:

- project name, with inline rename
- shape model and quality
- paint settings and paint action
- primary actions: generate (or stop) and export

version history opens from the corner of the 3d viewer. a bar at the bottom of the window shows the active download with a cancel button.

project view shows the inputs for the chosen mode and the active 3d result. every empty input offers try example.

onboarding offers fast start, best quality, everything, or skip.

model management supports install, pause, resume, retry, import, and remove.

all copy stays lowercase except modelr, class names, model ids, file paths, and protocol names.

## verification

headless tests cover the reducer, downloads, project storage, multi-view and sheet inputs, mesh export (3mf included), and mesh decimation.

test flow:

1. create project
2. import image
3. generate shape
4. paint texture
5. export glb
6. exit with success
