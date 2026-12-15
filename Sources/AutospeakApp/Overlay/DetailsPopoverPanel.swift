import AppKit
import AutospeakCore
import SwiftUI

@MainActor final class DetailsPopoverPanel {
  let panel = NSPanel(
    contentRect: CGRect(x: 0, y: 0, width: 410, height: 540),
    styleMask: [.titled, .nonactivatingPanel, .utilityWindow], backing: .buffered, defer: false)

  init(_ c: AutospeakCoordinator) {
    panel.title = "More Details (⌥D)"
    panel.level = .floating
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.contentView = NSHostingView(rootView: DetailsView(c: c))
  }

  func show(at window: CGRect) {
    guard let primary = NSScreen.screens.first else { return }
    let frame = CoordinateConverter.axToAppKit(rect: window, primaryHeight: primary.frame.height)
    var bestScreen = primary
    var bestArea: CGFloat = 0
    for candidate in NSScreen.screens {
      let overlap = candidate.frame.intersection(frame)
      if !overlap.isNull && !overlap.isEmpty {
        let area = overlap.width * overlap.height
        if area > bestArea {
          bestArea = area
          bestScreen = candidate
        }
      }
    }
    panel.setFrameTopLeftPoint(
      CGPoint(
        x: min(
          max(frame.maxX, bestScreen.visibleFrame.minX), bestScreen.visibleFrame.maxX - panel.frame.width),
        y: min(
          max(frame.maxY, bestScreen.visibleFrame.minY + panel.frame.height), bestScreen.visibleFrame.maxY))
    )
    panel.orderFrontRegardless()
  }
}

private struct DetailsView: View {
  @ObservedObject var c: AutospeakCoordinator
  @State private var prompt = ""

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Label(c.activeApp == .messages ? "Messages" : c.activeApp?.displayName ?? "Chat", systemImage: "text.bubble")
        Spacer()
        if c.config.refreshesOnDevice {
          Button("Refresh inline on this Mac", systemImage: "arrow.clockwise") {
            Task { await c.handleKeyEvent(.keyR(modifiers: .option)) }
          }
          .labelStyle(.iconOnly)
          .keyboardShortcut("r", modifiers: .option)
          .disabled(c.activeSnapshot?.canSuggestInline != true)
          .help("Refresh the inline suggestion on this Mac (⌥R)")
        }
        Button(c.config.usesLocalModel ? "Refresh via Codex" : "Refresh") {
          Task { await c.refreshDetails() }
        }
        .keyboardShortcut(c.config.refreshesOnDevice ? nil : KeyboardShortcut("r", modifiers: .option))
        Button("Close") { Task { await c.handleKeyEvent(.keyD(modifiers: .option)) } }
          .keyboardShortcut("d", modifiers: .option)
      }
      if c.isBusy { ProgressView() }
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          if let manualCopy = c.pendingManualCopyReply {
            VStack(alignment: .leading, spacing: 6) {
              Text("Couldn’t confirm insertion").bold()
              Text("Check the textbox before pasting.").font(.caption).foregroundStyle(.secondary)
              Text(manualCopy)
                .textSelection(.enabled)
              HStack {
                Button("Copy Reply") {
                  NSPasteboard.general.clearContents()
                  NSPasteboard.general.setString(manualCopy, forType: .string)
                  c.clearPendingManualCopy()
                }
                Button("Dismiss") { c.clearPendingManualCopy() }
              }
            }
            .padding(8)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
          }
          if let preview = c.previewedTruncatedSuggestion {
            VStack(alignment: .leading, spacing: 6) {
              Text("Full suggestion").bold()
              Text(preview.text)
                .textSelection(.enabled)
              HStack {
                let previewToken: DisplayedSuggestionToken? = c.activeSnapshot.flatMap { snap in
                  guard !c.isBusy, snap.canSuggestInline, snap.hasKeyboardFocus, c.bundleGenerationID == c.currentGenerationID else { return nil }
                  return DisplayedSuggestionToken(
                    generationID: c.bundleGenerationID,
                    suggestionID: preview.id,
                    text: preview.text,
                    focusToken: snap.focusToken
                  )
                }
                if c.usesEditorInput {
                  if previewToken != nil, c.selectedSuggestionIndex < 5 {
                    Text("Press \(c.selectedSuggestionIndex + 1) in the chat to insert.")
                      .font(.caption).foregroundStyle(.secondary)
                  }
                } else {
                  Button("Insert Full Reply") {
                    if let previewToken {
                      Task { _ = await c.acceptDisplayedSuggestion(previewToken) }
                    }
                  }
                  .disabled(previewToken == nil)
                }
                Button("Copy") {
                  NSPasteboard.general.clearContents()
                  NSPasteboard.general.setString(preview.text, forType: .string)
                }
              }
            }
            .padding(8)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
          }
          if let b = c.currentBundle {
            if !b.topicSummary.isEmpty {
              Text("Conversation").bold()
              Text(b.topicSummary)
            }
            if !b.terms.isEmpty { Text("Terms and slang").bold() }
            ForEach(Array(b.terms.prefix(PromptSanitizer.maxTerms))) {
              Text("\(Text($0.term).bold())  \($0.explanation)")
            }
            if let answer = b.answerToUserQuestion {
              Text("Answer").bold()
              Text(answer)
            }
            if !b.suggestions.isEmpty {
              Text(c.activeSnapshot?.draft == nil ? "Suggested replies" : "Suggested endings").bold()
            }
            ForEach(Array(b.suggestions.prefix(5).enumerated()), id: \.element.id) { i, s in
              let token = c.displayedToken(forSuggestionAt: i)
              HStack(spacing: 6) {
                Button {
                  if let token {
                    if c.usesEditorInput {
                      c.previewInline(token, at: i)
                    } else {
                      Task { _ = await c.acceptDisplayedSuggestion(token) }
                    }
                  }
                } label: {
                  HStack {
                    Text(String(i + 1))
                    Text(s.text)
                    Spacer()
                    if !s.tone.isEmpty {
                      Text(s.tone).font(.caption).padding(3).background(.thinMaterial, in: Capsule())
                    }
                  }
                }
                .disabled(c.isBusy || token == nil)
                .help(c.usesEditorInput ? "Show in the textbox" : "Insert into the textbox")
                Button {
                  NSPasteboard.general.clearContents()
                  NSPasteboard.general.setString(s.text, forType: .string)
                } label: {
                  Image(systemName: "doc.on.doc")
                }
                .help("Copy reply to clipboard")
              }
            }
          }
          if let error = c.lastErrorMessage, c.pendingManualCopyReply == nil { Text(error).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack {
        TextField("Ask what a term means or steer the reply", text: $prompt)
        Button(c.config.usesLocalModel ? "Ask Codex" : "Ask") {
          let input = prompt
          prompt = ""
          Task { await c.submitSteeringPrompt(input) }
        }.disabled(c.isBusy || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      if c.usesEditorInput && c.currentBundle?.suggestions.isEmpty == false {
        Text("Press a reply’s number in the chat to insert it, or click the reply to preview it inline.")
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .padding()
    .background(.regularMaterial)
    .onChange(of: c.memoryClearEpoch) { _, _ in prompt = "" }
    .onChange(of: c.isDetailsOpen) { _, open in if !open { prompt = "" } }
  }
}
