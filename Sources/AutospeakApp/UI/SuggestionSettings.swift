import AutospeakCore
import SwiftUI

struct ReplyExample: View {
  @Binding var sample: SetupExample

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("Coffee tomorrow?")
          .padding(.horizontal, 14).padding(.vertical, 8)
          .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        Spacer()
        if sample.accepted {
          Label("Inserted", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(Color.autospeak)
        } else {
          Text("Example").font(.callout).foregroundStyle(Color.autospeakSecondary)
        }
      }
      HStack(spacing: 8) {
        Image(systemName: "plus.circle").foregroundStyle(Color.autospeakSecondary).font(.system(size: 16))
          .accessibilityHidden(true)
        HStack(spacing: 1) {
          if !sample.accepted { Rectangle().fill(Color.autospeak).frame(width: 2, height: 17) }
          Text(sample.text).foregroundStyle(sample.accepted ? Color.primary : .autospeakSecondary)
          if sample.accepted { Rectangle().fill(Color.autospeak).frame(width: 2, height: 17) }
        }
        if !sample.accepted {
          Button { sample.accept() } label: {
            KeyLabel(key: "⇥ Tab")
          }
          .accessibilityLabel("Accept example reply").help("Accept example reply")
          .buttonStyle(.plain)
        }
        Spacer()
        Button {
          sample.next()
        } label: {
          Image(systemName: sample.accepted ? "arrow.uturn.backward" : "arrow.right.circle")
            .font(.system(size: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sample.accepted ? "Reset preview" : "Next example reply")
        .help(sample.accepted ? "Reset preview" : "Next example reply")
      }
      .padding(.horizontal, 13).frame(height: 41)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 13))
      .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(.primary.opacity(0.12)))
    }
    .padding(16)
    .background(Color.autospeak.opacity(0.085), in: RoundedRectangle(cornerRadius: 16))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Inline reply preview")
  }
}

struct DelayRow: View {
  let title: String
  @Binding var value: TimeInterval
  let options: [TimeInterval]
  init(_ title: String, _ value: Binding<TimeInterval>, _ options: [TimeInterval]) {
    self.title = title
    _value = value
    self.options = options
  }
  var body: some View {
    SettingRow(title) {
      Picker(title, selection: $value) {
        ForEach(Array(Set(options + [value])).sorted(), id: \.self) { number in
          Text(number == 0 ? "None" : "\(number.formatted()) s").tag(number)
        }
      }.labelsHidden().frame(width: 121, alignment: .trailing)
    }
  }
}

struct SuggestionSettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  @State private var timing = false
  @State private var sample = SetupExample()
  private let pauses: [TimeInterval] = [0.15, 0.4, 0.8, 1.2, 2, 3]
  private var automatic: Bool { c.config.conversation.automaticSuggestions }
  private var custom: Bool { c.config.personaStyle == .custom }

  var body: some View {
    ReplyExample(sample: $sample)
    SettingsCard {
      SettingSwitch("Suggest automatically", automatic ? nil : "Press ⌥R in a chat to request a suggestion.",
                    value: $c.config.conversation.automaticSuggestions)
      Divider()
      SettingSwitch("Continue while typing", "The model can read a single-line draft. Tab adds only the ending.",
                    value: $c.config.conversation.continueWhileTyping)
      if automatic {
        Divider()
        SettingSwitch("Instant suggestions",
                      custom ? "Custom style always uses the model." : "Suggest common replies and endings without a model request.",
                      value: $c.config.conversation.instantSuggestions).disabled(custom)
      }
    }
    SettingsCard("Writing style") {
      SettingRow("Reply style") {
        Picker("Reply style", selection: $c.config.personaStyle) {
          ForEach(ReplyPersonaStyle.allCases, id: \.self) { style in
            Text(style.displayName).tag(style)
          }
        }.labelsHidden().frame(width: 215, alignment: .trailing)
      }
      if custom {
        TextField("Style instructions", text: $c.config.customStylePrompt, axis: .vertical)
          .lineLimit(2...4).textFieldStyle(.roundedBorder).accessibilityLabel("Style instructions")
        SettingsHint("Saved on this Mac and included in model requests.").padding(.vertical, 10)
      }
      Divider()
      SettingSwitch("Match my messages", "Use your messages for style. After you send, replies wait for someone else to post.",
                    value: $c.config.conversation.matchMyStyle)
    }
    if automatic {
      SettingsCard {
        SettingSwitch("Prepare recent replies", c.config.usesLocalModel
                      ? "When you leave a chat, prepare a reply on this Mac. Keep up to eight chats in memory for five minutes."
                      : "Let pending \(c.config.provider.title) replies finish after switching apps. Keep up to eight chats in memory for five minutes.",
                      value: $c.config.conversation.prepareRecentReplies)
        Divider()
        DisclosureGroup("Timing", isExpanded: $timing) {
          VStack(alignment: .leading, spacing: 0) {
            if c.config.usesLocalModel {
              DelayRow("Empty textbox pause", $c.config.conversation.localEmptyDelay, [0] + pauses)
              DelayRow("Typing pause", $c.config.conversation.localTypingDelay, pauses)
            } else {
              if c.config.conversation.instantSuggestions && !custom {
                DelayRow("Empty textbox pause", $c.config.conversation.emptyEditorDelay, [0] + pauses)
                DelayRow("Typing pause", $c.config.debounceSeconds, pauses)
              } else {
                DelayRow("Pause before requests", $c.config.debounceSeconds, pauses)
              }
              DelayRow("Minimum time between CLI requests", $c.config.minimumRequestIntervalSeconds, [2, 3, 5, 10, 15, 30, 60, 120])
            }
          }
        }.padding(.vertical, 13)
      }
    }
  }
}

struct HistorySettings: View {
  @ObservedObject var c: AutospeakCoordinator
  @ObservedObject var session: SettingsSession
  private let windows = [0, 5, 15, 30, 60, 180, 360, 720, 1440, 4320, 10080]
  private let names = ["Visible only", "5 minutes", "15 minutes", "30 minutes", "1 hour", "3 hours",
                       "6 hours", "12 hours", "24 hours", "3 days", "7 days"]

  private var windowChoice: Binding<Int> {
    Binding(get: {
      let minutes = c.config.conversation.historyMinutes
      return session.customWindow || !windows.contains(minutes) ? -1 : minutes
    }, set: { selected in
      session.customWindow = selected == -1
      if !session.customWindow { c.config.conversation.historyMinutes = selected }
      else if c.config.conversation.historyMinutes == 0 { c.config.conversation.historyMinutes = 60 }
    })
  }

  private var imageNote: String {
    if c.config.provider != .codex { return "Image requests require Codex. \(c.config.provider.title) receives text only." }
    if c.config.conversation.historyMinutes != 0 { return "Select Visible only to allow images in Details." }
    return "Only identified incoming areas are included. Text recognition can miss sensitive details."
  }

  var body: some View {
    SettingsCard("Conversation context") {
      SettingRow("Message history") {
        Picker("Message history", selection: windowChoice) {
          ForEach(windows.indices, id: \.self) { i in Text(names[i]).tag(windows[i]) }
          Divider()
          Text("Custom…").tag(-1)
        }.labelsHidden().frame(width: 196, alignment: .trailing)
      }
      if windowChoice.wrappedValue == -1 {
        SettingRow("Minutes", "From 1 minute to 7 days") {
          HStack {
            TextField("Minutes", value: Binding(
              get: { c.config.conversation.historyMinutes },
              set: { c.config.conversation.historyMinutes = max(1, min(10_080, $0)) }
            ), format: .number).labelsHidden().frame(width: 92).textFieldStyle(.roundedBorder).accessibilityLabel("Minutes of history")
            Stepper("Minutes", value: $c.config.conversation.historyMinutes, in: 1...10_080).labelsHidden()
          }
        }
      }
      Divider()
      SettingRow("Text limit per request") {
        Picker("Text limit per request", selection: $c.config.conversation.contextCharacters) {
          let sizes = Set([4_000, 8_000, 16_000, 32_000, 64_000, c.config.conversation.contextCharacters])
          ForEach(sizes.sorted(), id: \.self) { amount in
            Text("\(amount.formatted()) characters").tag(amount)
          }
        }.labelsHidden().frame(width: 196, alignment: .trailing)
      }
      Divider()
      DelayRow("Check for changes", $c.config.conversation.refreshSeconds, [0.75, 1.5, 3, 5, 10, 30])
      if c.config.conversation.historyMinutes > 0 {
        Divider()
        SettingSwitch("Include visible messages without timestamps", "Use the time Autospeak first saw each message.",
                      value: $c.config.conversation.includeUndatedVisible)
      }
    }
    SettingsHint("Autospeak can read up to 512 loaded rows in the active chat, newest first. Apps may load only part of a thread.")
    SettingsCard("More Details") {
      SettingSwitch("Include an image of incoming messages", imageNote, value: Binding(
        get: { c.config.includesDetailsImage }, set: { c.config.attachScreenshotForDetails = $0 }
      )).disabled(c.config.provider != .codex || c.config.conversation.historyMinutes != 0)
    }
    SettingsCard("Memory") {
      SettingRow("Clear chat data", "Remove active chat context and cached replies from Autospeak. Requests already sent can’t be recalled.") {
        Button("Clear Memory", action: session.clear)
      }
    }
  }
}
