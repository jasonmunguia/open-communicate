import ComposableArchitecture
import SwiftUI

struct CaptureView: View {

  // MARK: Internal

  let store: StoreOf<CaptureFeature>

  var body: some View {
    VStack(spacing: 8) {
      Button {
        store.send(.selectRegionRequested)
      } label: {
        HStack(spacing: 8) {
          Image(systemName: "viewfinder")
          Text("Capture Region")
        }
        .font(.body.weight(.medium))
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(.glassProminent)
      .controlSize(.large)
      .keyboardShortcut(.defaultAction)

      if store.translationUnavailable {
        TranslationModelHint()
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
          .transition(.opacity)
      } else if let error = store.lastError {
        Label(error, systemImage: "exclamationmark.triangle.fill")
          .font(.caption)
          .foregroundStyle(.red)
          .frame(maxWidth: .infinity, alignment: .leading)
          .transition(.opacity)
      } else if store.isPreparingRecognition {
        // Relocated from the (now chromeless) overlay: while Vision loads its
        // cold document model the overlay is empty, and this is the only place
        // left that can say why.
        PreparingRecognitionNote()
          .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
          .transition(.opacity)
      }
    }
    .animation(.easeOut(duration: 0.15), value: store.lastError)
    .animation(.easeOut(duration: 0.15), value: store.translationUnavailable)
    .animation(.easeOut(duration: 0.15), value: store.isPreparingRecognition)
  }
}
