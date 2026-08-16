import ComposableArchitecture
import DependenciesMacros
import Foundation

// MARK: - TranslationCacheStoreClient

/// Persists the translation cache to disk (~/Library/Caches) so a relaunch
/// starts warm: previously translated screens paint from cache immediately
/// instead of re-hitting the translation engine.
@DependencyClient
struct TranslationCacheStoreClient {
  var load: @Sendable () async -> [CaptureFeature.TranslationCacheKey: String] = { [:] }
  var save: @Sendable (_ cache: [CaptureFeature.TranslationCacheKey: String]) async -> Void
}

extension TranslationCacheStoreClient: DependencyKey {
  /// Entry cap — at typical line lengths this is a few MB on disk.
  static let maxEntries = 6000

  static let liveValue = TranslationCacheStoreClient(
    load: {
      guard
        let url = cacheFileURL(),
        let data = try? Data(contentsOf: url),
        let cache = try? JSONDecoder().decode([CaptureFeature.TranslationCacheKey: String].self, from: data)
      else { return [:] }
      Log.translation.notice("Loaded \(cache.count, privacy: .public) cached translations from disk")
      return cache
    },
    save: { cache in
      guard let url = cacheFileURL() else { return }
      // Size cap: beyond the cap, drop arbitrary overflow (the cache is an
      // accelerator, not a record — losing entries only costs a re-translate).
      var trimmed = cache
      if trimmed.count > maxEntries {
        for key in trimmed.keys.prefix(trimmed.count - maxEntries) {
          trimmed[key] = nil
        }
      }
      guard let data = try? JSONEncoder().encode(trimmed) else { return }
      try? data.write(to: url, options: .atomic)
    }
  )

  private static func cacheFileURL() -> URL? {
    guard
      let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return nil }
    // Bundle-id-independent, like config.toml — dev and release builds share
    // the warm cache.
    let directory = base.appendingPathComponent("SwiftyCrow", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("translation-cache.json")
  }
}

extension DependencyValues {
  var translationCacheStore: TranslationCacheStoreClient {
    get { self[TranslationCacheStoreClient.self] }
    set { self[TranslationCacheStoreClient.self] = newValue }
  }
}
