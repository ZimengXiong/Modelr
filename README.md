# modelr

native macos app for local image → 3d: one photo, up to four tagged views, or one image sheet. both the shape and texture pipelines run in-process on [mlx swift](https://github.com/zimengxiong/hunyuan3d-swift) (no python, no pytorch, nothing leaves the machine) and render live in scenekit as they generate.

https://github.com/user-attachments/assets/555b455d-5e79-429d-8f7f-b768ad8bf8da

## models

modelr ships seven models: a small and a large shape model for one photo, three multi-view shape models, and a small and a large paint model. interested in integrating hunyuan3d into your app? checkout [hunyuan3d-swift](https://github.com/zimengxiong/hunyuan3d-swift)

times below are measured in-app on an M4 Max (with mesh decimation before paint).

| slot | checkpoint | notes | time |
|---|---|---|---|
| shape · small | `hunyuan3d-dit-v2-mini` (0.6b) | fastest, low ram | ~52 s |
| shape · large | `hunyuan3d-dit-v2-0-turbo` (1.1b) | 8-step consistency | ~57 s |
| paint · small | `hunyuan3d-paint-v2-0` | rgb color, 2048 atlas | ~94 s |
| paint · large | `hunyuan3d-paintpbr-v2-1` | pbr (albedo + metallic-roughness), 4096 atlas | ~139 s |
| shape · mv turbo | `hunyuan3d-dit-v2-mv-turbo` (1.1b) | 1-4 views, 5 steps, fastest, softer fine detail | ~98 s for 3 views (M2 16 GB, CLI) |
| shape · mv fast | `hunyuan3d-dit-v2-mv-fast` (1.1b) | 30 steps, more detail | ~331 s for 3 views (M2 16 GB) |
| shape · mv standard | `hunyuan3d-dit-v2-mv` (1.1b) | 30 steps with cfg, best and slowest | ~752 s for 3 views (M2 16 GB, CLI) |

the multi-view models use tencent's official `Hunyuan3D-2mv` weights as shipped. input is front / left / back / right slots, or one image sheet split by grid with ocr view labels; every empty input has a try example button. see [`docs/MULTIVIEW.md`](docs/MULTIVIEW.md).

export: glb, obj, stl, ply, and 3mf. a painted model exports to 3mf with 4, 8 or 16 colors per triangle for multi-color printers (bambu studio reads them on import).

## architecture!!

modelr is a simple app, but a lot of time went into designing a nice architecture for it, since generation, downloading, and painting take a lot of time, everything is designed to be responsive, including cancellations, no hung processes 😁. modelr is built around a single pure reducer: `reduce(state, event) -> (state', [Effect])`,
so the entire transition table (onboarding, downloads, shape, paint, cancel/fail edges,
stale-token protection) is unit-testable with no UI, network, or GPU. read
[`DESIGN.md`](DESIGN.md) for agents.

```
MainActor
  AppState (reducer + state)          Sources/Core/AppReducer.swift, AppState.swift,
    - AppPhase (onboarding/ready)                  AppEvent.swift, AppEffect.swift
    - ModelInstallStore [7 models]
    - ProjectStore [shape/paint jobs, versions]    Sources/ProjectStore.swift
        │ effects
   ┌────┴─────────────┬───────────────────┐
   DownloadManager    EngineArbiter        (swiftui views = pure f(state))
   URLSession +       actor: exclusive     Sources/ContentView.swift,
   Range resume +     GPU owner, single    OnboardingView, ModelManagerView,
   sha256 verify      model residency      ProjectDetailView, MeshViewer, …
   (Core/)            (Core/)
                         │
                ┌────────┴────────┐
                ShapeEngine        PaintEngine        (serial, off-main)
                → Hy3DMLX          → HunyuanPaintMLX   (vendored in Packages/)
```

## misc
everything lives under `~/Library/Application Support/Modelr/`:

```text
models/          one folder per installed model
projects.json    project index
projects/<uuid>/ inputs, masks, mesh and texture versions
```

set `MODELR_DATA_DIR` to run a build against another folder. `make install` builds debug and copies it to `/Applications`.

## install

modelr currently ships an apple-silicon build for macos 14 or later. download
[`Modelr.zip`](https://github.com/ZimengXiong/Modelr/releases/latest/download/Modelr.zip),
unzip it, and move `Modelr.app` to Applications. remove from quarentine:

```sh
xattr -dr com.apple.quarantine /Applications/Modelr.app
```
