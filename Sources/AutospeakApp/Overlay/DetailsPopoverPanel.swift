import AppKit
import AutospeakCore
import SwiftUI

@MainActor final class DetailsPopoverPanel {
  let panel: NSPanel
  private var lastWindow: CGRect?

  init(_ c: AutospeakCoordinator) {
    panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 448, height: 568),
                    styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView, .resizable],
                    backing: .buffered, defer: false)
    panel.title = "More Details"
    panel.titleVisibility = .hidden
    panel.titlebarAppearsTransparent = true
    panel.isMovableByWindowBackground = true
    panel.level = .floating
    panel.becomesKeyOnlyIfNeeded = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.host(DetailsView(c: c), minimum: CGSize(width: 368, height: 350))
  }

  /// Number keys use the bundle's original indices, including the row
  /// already visible in the preview. Extra choices are still clickable.
  static func replyRows(_ bundle: SuggestionBundle, excluding preview: ReplySuggestion?)
    -> [(offset: Int, element: ReplySuggestion)] {
    bundle.suggestions.enumerated().filter { $0.element.id != preview?.id }
  }

  static func placement(beside frame: CGRect, visible: CGRect, size: CGSize) -> CGRect {
    let width = min(size.width, visible.width)
    let height = min(size.height, visible.height)
    let right = frame.maxX + 8
    let left = frame.minX - 8 - width
    let x = right + width <= visible.maxX ? right : (left >= visible.minX ? left : visible.maxX - width)
    let y = min(visible.maxY, max(frame.maxY, visible.minY + height)) - height
    return CGRect(x: max(visible.minX, x), y: y, width: width, height: height)
  }

  func show(at window: CGRect) {
    guard !panel.isVisible || lastWindow != window, let primary = NSScreen.screens.first else { return }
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
    lastWindow = window
    panel.setFrame(Self.placement(beside: frame, visible: bestScreen.visibleFrame, size: panel.frame.size), display: true)
    panel.orderFrontRegardless()
  }
}

private struct DetailsView: View {
  @ObservedObject var c: AutospeakCoordinator

  var body: some View {
    let session = c.detailsSession
    if session.isOpen {
      DetailsContent(c: c, session: session).id(session)
    }
  }
}

private struct DetailsContent: View {
  @ObservedObject var c: AutospeakCoordinator
  let session: AutospeakCoordinator.DetailsSession
  @State private var prompt = ""
  @State private var copied: String?
  @State private var confirmation: Task<Void, Never>?
  private var provider: String { c.config.provider.title }
  private var canAsk: Bool { !c.isBusy && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  private var app: String { c.activeApp == .messages ? "Messages" : c.activeApp?.displayName ?? "Chat" }

  private func copy(_ text: String, key: String) {
    guard session == c.detailsSession else { return }
    NSPasteboard.general.clearContents()
    guard NSPasteboard.general.setString(text, forType: .string) else { return }
    confirmation?.cancel()
    copied = key
    confirmation = Task {
      do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
      copied = nil
    }
  }

  private func ask() {
    guard canAsk, session == c.detailsSession else { return }
    let input = prompt
    prompt = ""
    Task { await c.submitSteeringPrompt(input, in: session) }
  }

  private var header: some View {
    HStack(spacing: 10) {
      Image(systemName: "text.bubble.fill").font(.system(size: 16))
        .foregroundStyle(Color.autospeak).frame(width: 32, height: 32)
        .background(Color.autospeak.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 1) {
        Text(app).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
        Text("More Details").font(.callout).foregroundStyle(Color.autospeakSecondary)
      }
      Spacer(minLength: 0)
      if c.config.refreshesOnDevice {
        Button("Refresh local suggestion", systemImage: "desktopcomputer") {
          Task { await c.handleKeyEvent(.keyR(modifiers: .option), expectedDetailsSession: session) }
        }
        .labelStyle(.iconOnly).keyboardShortcut("r", modifiers: .option)
        .disabled(c.activeSnapshot?.canSuggestInline != true)
        .help("Refresh local suggestion (⌥R)")
      }
      Button("Refresh", systemImage: "arrow.clockwise") { Task { await c.refreshDetails(in: session) } }
        .labelStyle(.iconOnly)
        .disabled(c.isBusy)
        .keyboardShortcut(c.config.refreshesOnDevice ? nil : KeyboardShortcut("r", modifiers: .option))
        .accessibilityLabel("Refresh details with \(provider)")
        .help("Refresh details with \(provider)" + (c.config.refreshesOnDevice ? "" : " (⌥R)"))
      Button("Close", systemImage: "xmark") { c.closeDetails(in: session) }
        .labelStyle(.iconOnly).keyboardShortcut("d", modifiers: .option)
        .help("Close Details (⌥D)")
    }
    .buttonStyle(.bordered)
    .padding(.horizontal, 17).padding(.vertical, 13)
  }

  @ViewBuilder private var recovery: some View {
    if let manual = c.pendingManualCopyReply {
      SettingsCard("Check the draft before pasting") {
        Text(manual).textSelection(.enabled).padding(.vertical, 12)
        HStack {
          Button("Copy Reply") {
            guard session == c.detailsSession, c.pendingManualCopyReply == manual else { return }
            copy(manual, key: "manual")
            if copied == "manual" { c.clearPendingManualCopy() }
          }
          Button("Dismiss") {
            if session == c.detailsSession, c.pendingManualCopyReply == manual { c.clearPendingManualCopy() }
          }
        }.padding(.bottom, 12)
      }
    }
    if let preview = c.previewedTruncatedSuggestion {
      let token = c.displayedToken(forSuggestionAt: c.selectedSuggestionIndex)
      let draft = c.activeSnapshot?.draft
      let canInsert = token?.suggestionID == preview.id && token?.text == preview.text
      let title = draft == nil ? "Full reply" : "Full draft"
      SettingsCard(preview.tone.isEmpty ? title : title + " · " + preview.tone) {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          if canInsert && c.selectedSuggestionIndex < KeyboardStateMachine.numberedReplyLimit {
            KeyLabel(key: String(c.selectedSuggestionIndex + 1)).foregroundStyle(Color.autospeak)
          }
          Text("\(Text(verbatim: draft ?? "").foregroundStyle(Color.autospeakSecondary))\(Text(verbatim: preview.text))")
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 12)
        HStack {
          if c.usesEditorInput {
            if canInsert && c.selectedSuggestionIndex < KeyboardStateMachine.numberedReplyLimit {
              SettingsHint("Press \(c.selectedSuggestionIndex + 1) in the chat to insert.")
            }
          } else {
            Button(draft == nil ? "Insert Reply" : "Insert Ending") {
              if let token, canInsert {
                Task { _ = await c.acceptDisplayedSuggestion(token, in: session) }
              }
            }.disabled(!canInsert)
          }
          Spacer()
          Button(copied == "preview" ? "Copied" : (draft == nil ? "Copy" : "Copy Ending")) {
            copy(preview.text, key: "preview")
          }
        }.padding(.bottom, 12)
      }
    }
  }

  private func reply(_ s: ReplySuggestion, index: Int, showTone: Bool) -> some View {
    let token = c.displayedToken(forSuggestionAt: index)
    let key = s.id.uuidString
    let action = c.usesEditorInput ? "Preview" : "Insert"
    return HStack(spacing: 9) {
      Button {
        guard let token, session == c.detailsSession else { return }
        if c.usesEditorInput { c.previewInline(token, at: index) }
        else { Task { _ = await c.acceptDisplayedSuggestion(token, in: session) } }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          if index < KeyboardStateMachine.numberedReplyLimit {
            KeyLabel(key: String(index + 1)).foregroundStyle(Color.autospeak)
          } else {
            Image(systemName: c.usesEditorInput ? "eye" : "text.insert")
              .foregroundStyle(Color.autospeak).frame(width: 23)
          }
          VStack(alignment: .leading, spacing: 4) {
            Text(s.text).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            if showTone && !s.tone.isEmpty { Text(s.tone).font(.caption).foregroundStyle(Color.autospeakSecondary) }
          }
          Spacer(minLength: 0)
        }
        .padding(.vertical, 11).contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(c.isBusy || token == nil)
      .accessibilityLabel("\(action) reply \(index + 1), \(s.text)")
      .help("\(action) in the textbox")
      Button {
        copy(s.text, key: key)
      } label: {
        Image(systemName: copied == key ? "checkmark" : "doc.on.doc")
          .frame(width: 25, height: 28).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .foregroundStyle(copied == key ? Color.autospeak : Color.secondary)
      .accessibilityLabel(copied == key ? "Copied" : "Copy reply \(index + 1)")
      .help(copied == key ? "Copied" : "Copy reply")
    }
  }

  @ViewBuilder private func section(_ title: String, _ text: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.headline).accessibilityAddTraits(.isHeader)
      Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private func responses(_ bundle: SuggestionBundle) -> some View {
    if let answer = bundle.answerToUserQuestion { section("Answer", answer) }
    if !bundle.topicSummary.isEmpty { section("Conversation", bundle.topicSummary) }
    let preview = c.previewedTruncatedSuggestion
    let choices = DetailsPopoverPanel.replyRows(bundle, excluding: preview)
    if let first = choices.first {
      let tones = Set(choices.map(\.element.tone))
      let title = (preview == nil ? "Suggested " : "Other ") + (c.activeSnapshot?.draft == nil ? "replies" : "endings")
      SettingsCard(title + (tones.count == 1 && !first.element.tone.isEmpty ? " · " + first.element.tone : "")) {
        ForEach(choices, id: \.element.id) { i, s in
          if i != first.offset { Divider() }
          reply(s, index: i, showTone: tones.count > 1)
        }
      }
    }
    if !bundle.terms.isEmpty {
      VStack(alignment: .leading, spacing: 7) {
        Text("Terms and slang").font(.headline).accessibilityAddTraits(.isHeader)
        ForEach(Array(bundle.terms.prefix(PromptSanitizer.maxTerms))) {
          Text("\(Text($0.term).fontWeight(.medium))  \($0.explanation)")
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
      }
    }
  }

  private var question: some View {
    VStack(alignment: .leading, spacing: 8) {
      if c.usesEditorInput && c.currentBundle?.suggestions.isEmpty == false &&
        c.pendingManualCopyReply == nil && c.previewedTruncatedSuggestion == nil {
        SettingsHint("Click to preview. In chat, press the number to insert.")
      }
      HStack(spacing: 8) {
        TextField("Question or reply instructions", text: $prompt)
          .textFieldStyle(.roundedBorder).accessibilityLabel("Question or reply instructions").onSubmit(ask)
        Button("Ask \(provider)", action: ask)
          .buttonStyle(.borderedProminent).disabled(!canAsk)
      }.controlSize(.large)
    }.padding(.horizontal, 17).padding(.vertical, 12)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      Divider()
      ScrollViewReader { scroll in
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if c.isBusy {
              HStack {
                ProgressView().controlSize(.small)
                Text(c.isCapturing ? "Checking conversation…" : "Waiting for \(provider)…")
                  .foregroundStyle(Color.autospeakSecondary)
              }
            }
            recovery
            if let error = c.lastErrorMessage, c.pendingManualCopyReply == nil {
              Label(error, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            }
            if let bundle = c.currentBundle {
              responses(bundle)
            } else if !c.isBusy && c.lastErrorMessage == nil && c.pendingManualCopyReply == nil {
              SettingsHint("No suggestions. Refresh after selecting a chat.")
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(17).id("top")
        }
        .onChange(of: c.isBusy) { _, _ in scroll.scrollTo("top", anchor: .top) }
      }
      Divider()
      question
    }
    .background(Color(nsColor: .windowBackgroundColor))
    .tint(Color.autospeakFill)
    .ignoresSafeArea()
    .onDisappear { confirmation?.cancel() }
  }
}
