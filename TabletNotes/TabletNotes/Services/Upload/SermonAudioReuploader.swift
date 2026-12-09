import Foundation
import SwiftData

/// Production `SermonAudioReuploading`: uploads the on-device file if it
/// exists, otherwise returns nil so Retry uses the cloud object.
@MainActor
final class SermonAudioReuploader: SermonAudioReuploading {
    private let modelContext: ModelContext
    private let gateway: SermonSyncRemoteGateway

    init(
        modelContext: ModelContext,
        gateway: SermonSyncRemoteGateway? = nil
    ) {
        self.modelContext = modelContext
        self.gateway = gateway ?? SermonSyncRemoteGateway(supabaseService: SupabaseService.shared)
    }

    func reuploadLocalAudio(for sermonId: UUID) async throws -> String? {
        let descriptor = FetchDescriptor<Sermon>(
            predicate: #Predicate<Sermon> { $0.id == sermonId }
        )
        guard let sermon = try modelContext.fetch(descriptor).first else { return nil }
        guard FileManager.default.fileExists(atPath: sermon.audioFileURL.path) else {
            return nil
        }
        return try await gateway.uploadAudioObject(
            localFile: sermon.audioFileURL,
            sermonLocalId: sermon.id
        )
    }
}
