//
//  ContentView.swift
//  TabletNotes
//
//  Created by Baise Thomas on 6/6/25.
//

import Foundation
import SwiftUI
import SwiftData
// import TabletNotes // Uncomment if models are in a separate module

struct SermonTranscriptPlaceholder: Equatable {
    let title: String
    let subtitle: String
    let showsRetry: Bool
}

/// List/home status label. `hasUploaded` is `remoteId != nil`; `uploadBlock`
/// is the local-only 413 marker. New parameters default so existing tests of
/// already-uploaded sermons keep compiling; the TAB-147 tests pass the real
/// values and fail until the body honours them.
@MainActor
func sermonStatusText(
    transcriptionStatus: String,
    summaryStatus: String,
    hasUploaded: Bool = true,
    uploadBlock: String? = nil
) -> (String, Color) {
    // Terminal states first. They fell through to the final `else` before
    // TAB-85, so a recording the pipeline had given up on was listed as a green
    // "Ready" — the row said done, the detail view said pending.
    //
    // TAB-147 (red): hasUploaded / uploadBlock are accepted and ignored so the
    // new tests compile and fail. The green commit reads them first.
    _ = hasUploaded
    _ = uploadBlock
    if transcriptionStatus == SermonStageStatus.failedPermanent.rawValue
        || summaryStatus == SermonStageStatus.failedPermanent.rawValue {
        return ("Couldn't process", .red)
    } else if transcriptionStatus == SermonStageStatus.noSpeech.rawValue {
        return ("No speech detected", .secondary)
    } else if transcriptionStatus == "failed" || summaryStatus == "failed" {
        return ("Failed", .red)
    } else if transcriptionStatus == "processing" || summaryStatus == "processing" {
        return ("Processing...", .orange)
    } else if transcriptionStatus == "pending" {
        return ("Transcribing...", .orange)
    } else if summaryStatus == "pending" {
        return ("Processing...", .orange)
    } else {
        return ("Ready", .green)
    }
}

/// Detail-view copy for a sermon with no transcript yet. TAB-147 (red): the
/// new arguments are ignored so tests that expect "Waiting to upload" /
/// "Too large to upload" fail until the green commit.
func sermonTranscriptPlaceholder(
    transcriptionStatus: String,
    hasUploaded: Bool = true,
    uploadBlock: String? = nil,
    hasLocalAudio: Bool = true
) -> SermonTranscriptPlaceholder? {
    _ = hasUploaded
    _ = uploadBlock
    _ = hasLocalAudio
    switch transcriptionStatus {
    case "pending":
        return SermonTranscriptPlaceholder(
            title: "Transcription Pending",
            subtitle: "This recording was saved for later processing. Tap retry when you're back online.",
            showsRetry: true
        )
    case "failed":
        return SermonTranscriptPlaceholder(
            title: "Transcription Failed",
            subtitle: "We couldn't transcribe this sermon. Please check your audio file and try again.",
            showsRetry: true
        )
    case SermonStageStatus.failedPermanent.rawValue:
        return SermonTranscriptPlaceholder(
            title: "Couldn't Transcribe This Recording",
            subtitle: "We tried several times and had to stop. The audio may be incomplete or unreadable. Your recording is still saved — tap Retry if you want us to try again.",
            showsRetry: true
        )
    default:
        return nil
    }
}

struct ContentView: View {
    var sermonService: SermonService
    @State private var showServiceTypeModal = false
    @State private var selectedServiceType: String? = nil
    var onStartRecording: ((String) -> Void)?
    var onViewPastSermons: (() -> Void)?
    let serviceTypes = ["Sermon", "Bible Study", "Youth Group", "Conference"]

    var body: some View {
        VStack(spacing: 0) {
            HeaderView(title: "TabletNotes", showLogo: true, showSearch: true, showSyncStatus: true, showBack: false, syncStatus: HeaderView.SyncStatus.synced)
            Spacer(minLength: 0)
            VStack(spacing: 24) {
                Text("Tablet Notes Home")
                    .font(.largeTitle)
                    .padding()
                Button("Start Recording") {
                    onStartRecording?("")
                }
                .buttonStyle(.borderedProminent)
                Button("View Past Sermons") {
                    onViewPastSermons?()
                }
                .foregroundColor(.blue)
                .padding(.top, 16)
            }
            if sermonService.sermons.isEmpty {
                Spacer()
                Text("No sermons yet. Start recording")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List {
                    ForEach(sermonService.sermons) { sermon in
                        let (statusText, statusColor) = sermonStatusText(transcriptionStatus: sermon.transcriptionStatus, summaryStatus: sermon.summaryStatus)
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(sermon.title)
                                    .font(.headline)
                                Text(sermon.serviceType)
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                Text(sermon.date, style: .date)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text(statusText)
                                .font(.caption)
                                .foregroundColor(statusColor)
                                .padding(6)
                                .background(statusColor.opacity(0.1))
                                .cornerRadius(8)
                        }
                    }
                }
                .listStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

#Preview {
    ContentView(sermonService: SermonService(modelContext: try! ModelContext(ModelContainer(for: Sermon.self, Note.self, Transcript.self, Summary.self, ProcessingJob.self, TranscriptSegment.self))))
}
