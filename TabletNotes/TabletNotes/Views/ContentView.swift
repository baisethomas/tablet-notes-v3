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

/// List/home status label. `hasUploaded` is a non-empty `remoteId`; `uploadBlock`
/// is the local-only 413 marker. Defaults keep existing tests of already-uploaded
/// sermons compiling without extra arguments.
@MainActor
func sermonStatusText(
    transcriptionStatus: String,
    summaryStatus: String,
    hasUploaded: Bool = true,
    uploadBlock: String? = nil
) -> (String, Color) {
    // Upload block / not-yet-uploaded first so the list matches the detail
    // placeholder: a failed_permanent sermon that just hit 413 must read
    // "Too large to upload", not "Couldn't process". ContentView and
    // SermonListView both call this helper (the list via sermonRowStatusBadge).
    // Terminal pipeline states then follow; they used to fall through to
    // "Ready" before TAB-85.
    if AudioUploadFailure.shouldSkipAutomaticUpload(block: uploadBlock) {
        return ("Too large to upload", .red)
    } else if !hasUploaded {
        return ("Waiting to upload", .orange)
    } else if transcriptionStatus == SermonStageStatus.failedPermanent.rawValue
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

/// Detail-view copy for a sermon with no transcript yet.
func sermonTranscriptPlaceholder(
    transcriptionStatus: String,
    hasUploaded: Bool = true,
    uploadBlock: String? = nil,
    hasLocalAudio: Bool = true
) -> SermonTranscriptPlaceholder? {
    if AudioUploadFailure.shouldSkipAutomaticUpload(block: uploadBlock) {
        let subtitle = hasLocalAudio
            ? "This recording is saved on this device but the server refused the upload because the file is too large. It will not retry on its own. Tap Retry after the size limit is raised."
            : "This device doesn't have the recording file. An earlier upload was refused because the file was too large. It will not retry on its own."
        return SermonTranscriptPlaceholder(
            title: "Too large to upload",
            subtitle: subtitle,
            showsRetry: true
        )
    }
    if !hasUploaded {
        let subtitle = hasLocalAudio
            ? "This recording is saved on this device and has not reached the server yet. Tap Retry to upload it."
            : "This device doesn't have the recording file, and it has not reached the server yet."
        return SermonTranscriptPlaceholder(
            title: "Waiting to upload",
            subtitle: subtitle,
            showsRetry: true
        )
    }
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
        let subtitle = hasLocalAudio
            ? "We tried several times and had to stop. The audio may be incomplete or unreadable. Your recording is still saved — tap Retry if you want us to try again."
            : "We tried several times and had to stop. This device doesn't have the recording file, so Retry will use the copy already in the cloud."
        return SermonTranscriptPlaceholder(
            title: "Couldn't Transcribe This Recording",
            subtitle: subtitle,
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
                        let (statusText, statusColor) = sermonStatusText(
                            transcriptionStatus: sermon.transcriptionStatus,
                            summaryStatus: sermon.summaryStatus,
                            hasUploaded: !(sermon.remoteId ?? "").isEmpty,
                            uploadBlock: sermon.audioUploadBlock
                        )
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
