import ComposableArchitecture
import DependenciesMacros

// MARK: - LanguageCatalogClient

/// The translation/OCR languages installed on this device. Wrapping the
/// Translation · Vision availability query keeps it controllable in reducers.
@DependencyClient
struct LanguageCatalogClient {
  /// Supported languages. When `intersectedWithOCR` is true, narrows to ones
  /// Vision can also recognize — appropriate for source pickers.
  var supported: @Sendable (_ intersectedWithOCR: Bool) async -> [Language] = { _ in [] }
  /// On-device model status for a (source → target) pair — drives the
  /// installed-models readout in Settings.
  var pairStatus: @Sendable (_ source: Language, _ target: Language) async -> TranslationModelStatus = { _, _ in
    .unsupported
  }
}

extension LanguageCatalogClient: DependencyKey {
  static let liveValue = LanguageCatalogClient(
    supported: { intersectedWithOCR in
      await Language.systemSupported(intersectedWithOCR: intersectedWithOCR)
    },
    pairStatus: { source, target in
      await Language.pairStatus(source: source, target: target)
    }
  )
}

extension DependencyValues {
  var languageCatalog: LanguageCatalogClient {
    get { self[LanguageCatalogClient.self] }
    set { self[LanguageCatalogClient.self] = newValue }
  }
}
