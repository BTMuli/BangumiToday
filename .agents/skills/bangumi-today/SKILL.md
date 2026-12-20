---
name: bangumi-today
description: "Navigate, analyze, and modify the BangumiToday Flutter codebase: its layered architecture, Bangumi.tv API and OAuth, Mikan/AniBT/Comicat RSS aggregation, BMF subscriptions, the bundled bt_download engine protocol, SQLite/Hive persistence, Riverpod state, and the Windows build/release pipeline. Use when working on this repo's Dart code, deciding where a change belongs, adding pages, models, database tables, or features, or running project-specific build, test, and commit workflows. Do not use for driving or profiling the running app - use $flutter-mcp and $flutter-agent-lens for those."
---

# BangumiToday Codebase

## Overview

BangumiToday is a desktop-only Flutter app (Windows/macOS) that aggregates Bangumi.tv data with Mikan / AniBT / Comicat RSS feeds. Features: today calendar, subject search & detail, user collection, "RSS & BMF" subscriptions (with torrent download), and a BitTorrent download manager backed by the bundled `bt_download` engine.

Stack: `fluent_ui` + `flutter_acrylic` (UI), Riverpod 3 via `flutter_riverpod` (state), SQLite via `drift` + Hive CE (storage), `dio` (network), `json_serializable` (codegen).

## Skill boundaries

- This skill: static codebase knowledge, architecture, domain model, conventions.
- `$flutter-mcp`: launching/driving the app, tests, analyze/format, pub dependencies, widget tree inspection.
- `$flutter-agent-lens`: profiling/debugging a running app (jank, memory, CPU, network).

## Codebase map

| Path | Responsibility |
|---|---|
| `lib/main.dart` | Startup sequence, background service bootstrap, global ProviderContainer |
| `lib/app.dart` | FluentApp shell, theme / window material sync |
| `lib/controller/` | Page-scoped controllers (nav index, progress) |
| `lib/core/` | Cross-cutting: constants, cache, layout, theme, services, errors, utils |
| `lib/data/` + `lib/domain/` | Bangumi/BMF repositories；`data/parsers/` 为无状态解析器 |
| `lib/database/` | SQLite access: `drift/`（`BtDatabase` v3 + 10 张表的 schema、迁移与生成代码）、`app/` (AppConfig, AppBmf, subscriptions/RSS cache, playback, Mikan credential) and `bangumi/` (user, collection, data); `bt_hive.dart` opens Hive boxes |
| `lib/models/` | JSON / Hive / database models with generated `.g.dart`（含 `mikan/`） |
| `lib/pages/` | Feature pages (`download`, `app_setting`, `bangumi_calendar`, `rss_bmf`, `subject_detail`, `subject_search`, `user_collection`) + 仅该页使用的组件 |
| `lib/providers/` | Riverpod provider exports；`bangumi_providers.dart` / `bmf_providers.dart` 组装仓储 |
| `lib/request/` | dio clients: `bangumi/`, `rss/`, `mikan/`, `core/` (BtrClient, RequestManager) |
| `lib/store/` | Riverpod Notifier / AsyncNotifier stores (app, nav, account, BMF, download, tracker) + playback ChangeNotifier + Hive boxes |
| `lib/tools/` | 过渡目录，目前只剩日志工具 |
| `lib/ui/` | Shared dialogs, infobars, icons, engine switch |
| `lib/widgets/` | 共享组件（`common/`、`shell/`、`bangumi/`、`subject_detail/`、`bmf/`、`rss/`）；仅 ≥2 页复用时放这里 |
| `repos/bt_download` | C++ download engine submodule (CMake/vcpkg, libtorrent) |

### BangumiToday 与 bt_download 的协议对齐

- `bangumi_today` 与 `repos/bt_download` 始终作为同一版本发布，协议实现与客户端严格同步；协议字段变更必须同时修改两端并一起验证。
- 不需要为旧版引擎或旧版客户端增加兼容解析、字段缺省值、名称推断或行为回退。协议字段应按当前契约直接解析，缺失或类型错误应尽早暴露。

## Core workflows

### Decide where a change belongs

- UI page: add under `lib/pages/<feature>/`; page-only components stay there, shared ones go to `lib/widgets/<feature>/`. Register as a constant `PaneItem` in `lib/widgets/shell/nav.dart` or add dynamically via `BTNavStore.addNavItemB(subject: id)` (subject detail tabs).
- Data model: add under `lib/models/` with `@JsonSerializable()` and regenerate `.g.dart`.
- Database table / column: define the schema in `lib/database/drift/tables/` and add a versioned, validated migration owned by `BtDatabase`; keep legacy conversion in `drift/migrations/` and never put DDL in accessors.
- Network call: extend `BtrBangumiApi`, `BtrMikanApi`, or the RSS clients; wrap with `RequestManager` (dedup/cancel) and cache via `BTCacheManager`.
- Background work: add a singleton service in `lib/core/services/` with an `instance`; wire it into `_initBackgroundServices()` in `lib/main.dart`.

### Add or change UI action buttons

- Read the project [UI interaction rules](../../../AGENTS.md#ui-interaction) before adding or changing toolbar, list, or card actions. These rules define the compact icon-button convention, action visibility, tooltips, and loading states; keep the rules in AGENTS.md rather than duplicating them here.
- Inspect neighboring controls and existing shared components before choosing a widget or layout. The download list's [_TaskActions](../../../lib/pages/download/download_page/task_card.dart) is a concrete example of flat icon actions. Adding a feature or optimizing a list does not by itself request a different button style or menu structure.

### Add a JSON model

1. Create `lib/models/<domain>/<name>.dart` with `part '<name>.g.dart';` and `@JsonSerializable()`.
2. Run `dart run build_runner build --delete-conflicting-outputs`.
3. Commit the generated `.g.dart` files (they are checked in; formatting excludes them).

### Add a SQLite table or column

Tables live in `lib/database/drift/tables/` (`@DataClassName(...)`, explicit `.named()` for camelCase columns) and are registered in `@DriftDatabase(tables: [...])` in `lib/database/drift/bt_database.dart`. Regenerate with `dart run build_runner build --delete-conflicting-outputs` and commit `bt_database.g.dart` / `drift_schema` artifacts as the project already does.

Accessors (`lib/database/app/*.dart`, `lib/database/bangumi/*.dart`) hold no DDL: they get the connection from `BTSqlite().db` and use Drift's typed API, converting rows to models with `row.toJson()` plus the model's `fromJson` / `fromSqlJson`. Structure changes are owned by `BtDatabase.migration` (currently v3, 10 tables; `onCreate` / `onUpgrade` convert data and `beforeOpen` validates the resulting schema and foreign keys), so never re-add `preCheck()` / `ALTER TABLE` in an accessor. See [architecture](references/architecture.md#sqlite-btsqlite--btdatabase) for the current table responsibilities.

### Code quality (local, before commit)

- `dart format --output=none --set-exit-if-changed lib`
- `dart analyze --fatal-infos --fatal-warnings lib`
- Windows bundle check: `./scripts/verify_windows_bundle.ps1 -BundlePath build/windows/x64/runner/Debug` after `flutter build windows --debug`
- Import sorting: `dart run import_sorter:main`
- Lint traps in `analysis_options.yaml`: 80-char line limit, `unawaited_futures`, `always_declare_return_types`, `prefer_relative_imports`.

## Runtime requirements

- Flutter **3.52.0-0.2.pre beta** is the pinned development and CI baseline (`pubspec.yaml` requires >= 3.52.0-0.2.pre < 3.53.0) to include the Windows ANGLE fix for crashes when creating a second engine ([Flutter issue](https://github.com/flutter/flutter/issues/197347), [ANGLE issue](https://issues.angleproject.org/issues/587081198)). Use its bundled Dart **3.15.0 (build 3.15.0-235.1.beta)**; the declared Dart constraint remains >= 3.9.0 < 4.0.0. Older stable 3.44.x misses the required OverlayPortal layout fix and is unsupported.
- macOS targets Apple Silicon arm64 with a minimum system version of **15.0**. Runner, CocoaPods, new download-engine builds, and the vcpkg triplet use that baseline. Existing helpers built for 13.0 may be reused after their unchanged manifest, hashes, architecture, and actual Mach-O deployment target are validated; do not relabel old artifacts or build the app/engine without the user's explicit request.
- Local run needs a gitignored `.dart-define.json` with `BANGUMI_APP_ID` / `BANGUMI_APP_SECRET` (create an app at https://bgm.tv/dev/app):
  `flutter run --dart-define-from-file=.dart-define.json`
- `repos/bt_download` must exist: `git submodule update --init --recursive`.
- Install hooks once: `dart run husky install` (enables lint-staged).

## Git & commits

- Do not commit on your own initiative: finish the change, clean up throwaway files, and report; only commit when the user explicitly asks. See AGENTS.md.
- Commit language and style are fixed in AGENTS.md: Chinese subjects and bodies, with a concise imperative description in the subject. Do not read Git history to infer them or imitate past wording.
- Commit messages use Gitmoji (`<emoji> <description>`), with no Conventional Commit prefixes. Use the project [gitmoji-commit skill](../gitmoji-commit/SKILL.md) and its selection reference to choose from official semantics according to the commit's primary intent and staged diff; compare specific-purpose icons before generic ones. See AGENTS.md.
- `lint-staged` runs on commit; committing many files at once spawns heavy processes that can freeze the machine - keep each commit to at most ~10 files and use `amend` for the remainder.

## Plan documents (docs/)

- When the user asks to create a plan (design, proposal, or refactoring plan), write the plan document under `docs/`; feature plans follow the existing `docs/feat/` convention with a short descriptive filename.
- Do not commit plan documents to git by default; keep them out of `git add` / commit unless the user explicitly asks to commit them.
- While executing tasks against a plan, update the plan document as work progresses: mark completed items, record any deviations from the plan, and refresh status and remaining todos so the document always reflects the latest state.

## References

Read only what the task needs:

- `references/architecture.md` - startup sequence, data flow, state/persistence, request layer, key singletons. Read when tracing a feature end-to-end or deciding where code belongs.
- `references/domain.md` - Bangumi API/OAuth/mirrors, BangumiData, RSS sources, BMF model and refresh semantics, bt_download engine protocol. Read when touching network or domain logic.
- `references/build-release.md` - env vars, local dev run, `dev_build.ps1`, bundle verification, CI/release workflows, MSIX. Read before building or packaging.
