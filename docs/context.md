# Skarnik for iOS: Project Overview

## Project Idea
**Skarnik** is a comprehensive Russian-Belarusian, Belarusian-Russian, and Belarusian explanatory (TSBM) dictionary application for iOS. The app provides quick search and detailed word entries, including word stress and spelling information.

## Architecture
The project uses a hybrid architecture combining established UIKit patterns with modern SwiftUI and Combine.

- **Presentation Layer:**
    - **UIKit:** Used for the main application structure, including `SKSplitViewController`, `SKSearchWordsTableViewController`, and `SKVocabulariesTableViewController`.
    - **SwiftUI:** Employed for specific features like the `SKWordStressView` and the `WordWidget`.
    - **MVVM + Combine:** The `SKWordDetailsViewController` and `SKWordStressView` follow the Model-View-ViewModel pattern, using Combine for reactive state management.
- **Data Layer:**
    - **Local Indexing:** A local SQLite database (`vocabulary.db`) stores the word list, allowing for fast, offline-capable searching and indexing.
    - **Remote Fetching:** Detailed word translations come from a downloaded offline dictionary, then Supabase `main_word`, then the skarnik_admin API. The order is the same in every Skarnik app (db → Supabase → API, Aleh 2026-11-05).
    - **Supplementary Data:** Pronunciation (word stress) and spelling suggestions are retrieved from `starnik.by`.
- **Services & Managers:**
    - **SKVocabularyIndex:** The primary interface for querying the local SQLite database.
    - **SKTranslationSource (protocol):** Defines the interface for all translation data sources. Concrete implementations: `SKLocalTranslationSource` (downloaded offline dictionaries), `SKSupabaseTranslationSource` (Supabase `main_word`), `SKApiTranslationSource` (skarnik_admin JSON API). `SKSkarnikTranslation.pageUrl` gives the entry's `skarnik.app/r/...` address (shared, logged and shown in issue reports). `SKFallbackTranslationSource.shared` is Supabase → API (used by the widget, which cannot read the offline store); `sharedWithLocalCache` puts the local store first (word details). All defined in `SKTranslationSource.swift`.
    - **Offline dictionary downloads (`OfflineDictionaries/`):** `SKOfflineDictionaryCloudSource` reads skarnik.app's app shards (`/offline-data/apps/manifest.json`, then one gzipped NDJSON shard of 10,000 word ids per page, raw translation HTML), not Supabase: every full read of `main_word` costs Supabase egress, and the Free plan allows 5 GB a month (skarnik.app#40). The resume cursor is a word id (`offlineDictionaryWordCursorsKey`); an old Supabase row-id cursor (`offlineDictionaryCursorsKey`) makes an unfinished download start over.
    - **SKHTTPClient (`URLSession+Skarnik.swift`):** all Supabase, admin API and stress requests go through `URLSession.skarnikDownload`, which uses one 20 MB `URLCache` managed by hand: a 2xx GET is served from cache for a fixed 24 h whatever the server's headers say, and on a network failure (`URLError`, not cancellation or an HTTP error status) a cached copy of any age is served. No ETags or revalidation. Same rules as skarnik_android's OkHttp client.
    - **SKStarnikByController:** Handles word stress/spelling data fetching and parsing.
    - **SKStorageController:** Manages user search history using `UserDefaults`.
    - **SKAnalyticsManager:** A wrapper for Firebase and debug analytics.
    - **SKCrashReporting / SKErrorReporting:** Sentry crash reporting (release builds with a DSN only) and the `logError(_:tag:)` helper for caught errors (type, code and tag only). See [crash-reporting-and-analytics.md](crash-reporting-and-analytics.md).
    - **SKWhatsNewController:** "What's new" after an update. Notes ship in the app (`SKWhatsNewCatalog`, newest first, Belarusian); the sheet (`SKWhatsNewView`) shows once on the first launch of a version that has notes, never on a fresh install, and Settings → «Што новага» lists all releases. Add a catalog entry in the same PR as any user-visible change.
    - **SKWordFetchService:** Orchestrates word retrieval for features like the "Word of the Day" widget. Accepts `SKTranslationSource` via init (defaults to `SKFallbackTranslationSource.shared`).

## Tech Stack
- **Language:** Swift
- **UI Frameworks:** UIKit (Storyboards & Programmatic), SwiftUI, WidgetKit.
- **Reactive Framework:** Combine.
- **Database:** SQLite (via [SQLite.swift](https://github.com/stephencelis/SQLite.swift)).
- **Networking:** `URLSession` with custom extensions.
- **HTML Parsing:** [SwiftSoup](https://github.com/scinfu/SwiftSoup).
- **Analytics:** Firebase (Google Analytics).
- **Crash reporting:** Sentry (`sentry-cocoa` via SPM). No Firebase Crashlytics.
- **Dependency Management:** Swift Package Manager (SPM).
- **Localization:** Supports Belarusian (`be`) and Base (likely Russian/English defaults).

## Key Files & Directories
- `Skarnik/Shared/SKVocabularyIndex.swift`: Local database queries.
- `Skarnik/Shared/SKTranslationSource.swift`: Main translation fetching logic.
- `Skarnik/SKSearchWordsTableViewController.swift`: Search UI.
- `Skarnik/SKWordDetailsViewController.swift`: Word entry display (MVVM).
- `WordWidget/`: iOS Widget implementation.
- `Skarnik/vocabulary.db`: The core search index.
- `SkarnikTests/SKTranslationSourceTests.swift`: Unit tests for translation logic and HTML parsing.

## Testing Strategy
- **Unit Tests:** Focus on testing core business logic, such as HTML parsing, URL generation, and color conversion.
- **Mocking:** Currently, the project requires `@testable import` to access internal methods. `SKTranslationSource` protocol enables injecting mock sources into `SKWordDetailsViewModel` and `SKWordFetchService` via their `init(translationSource:)` parameter. Future improvements could include Dependency Injection to allow easier mocking of `URLSession` and `SKVocabularyIndex`.
- **Async Tests:** Modern Swift concurrency (`async/await`) is used in tests for methods like `attributedString`.

## Coding Standards

### Swift Style
- Use Swift 6 strict concurrency
- Prefer `@Observable` over `ObservableObject`
- Use `async/await` for all async operations
- Follow Apple's Swift API Design Guidelines
- Use `guard` for early exits
- Prefer value types (structs) over reference types (classes)

### SwiftUI Patterns
- Extract views when they exceed 100 lines
- Use `@State` for local view state only
- Use `@Environment` for dependency injection
- Prefer `NavigationStack` over deprecated `NavigationView`
- Use `@Bindable` for bindings to @Observable objects

### Navigation Pattern
```swift
// Use NavigationStack with type-safe routing
enum Route: Hashable {
    case detail(Item)
    case settings
}

NavigationStack(path: $router.path) {
    ContentView()
        .navigationDestination(for: Route.self) { route in
            // Handle routing
        }
}
```

### Error Handling
```swift
// Always use typed errors
enum AppError: LocalizedError {
    case networkError(underlying: Error)
    case validationError(message: String)
    
    var errorDescription: String? {
        switch self {
        case .networkError(let error): return error.localizedDescription
        case .validationError(let msg): return msg
        }
    }
}
```

## Testing Requirements
- Unit tests for all ViewModels
- UI tests for critical user flows
- Use Swift Testing framework (`@Test`, `#expect`)
- Minimum 80% code coverage for business logic

## Git
- Never push over SSH (`origin` is `git@github.com:...`, and the SSH key is not available to agents). Push over HTTPS with the `gh` credentials instead: `git -c credential.helper='!gh auth git-credential' push -u https://github.com/alehmazok/skarnik_ios.git <branch>`. Use `gh` for PRs, issues and comments.

## DO NOT
- Write UITests during scaffolding phase
- Use deprecated APIs (UIKit when SwiftUI suffices)
- Create massive monolithic views
- Use force unwrapping (`!`) without justification
- Ignore Swift 6 concurrency warnings

