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
      }
      HStack(spacing: 8) {
        Image(systemName: "plus.circle").foregroundStyle(Color.autospeakSecondary).font(.system(size: 16))
          .accessibilityHidden(true)
        HStack(spacing: 1) {
          if !sample.accepted { Rectangle().fill(Color.autospeak).frame(width: 2, height: 17) }
          Text(sample.text).foregroundStyle(sample.accepted ? Color.primary : .autospeakSecondary)
          if sample.accepted { Rectangle().fill(Color.autospeak).frame(width: 2, height: 17) }
        }
        if sample.accepted {
          Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.autospeak)
            .accessibilityLabel("Reply inserted")
        } else {
          Button { sample.accept() } label: {
            KeyLabel(key: "⇥ Tab")
          }
          .accessibilityLabel("Insert reply").help("Insert reply")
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
        .accessibilityLabel(sample.accepted ? "Reset preview" : "Next reply")
        .help(sample.accepted ? "Reset preview" : "Next reply")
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
      SettingSwitch("Suggest automatically", automatic ? nil : "Press ⌥R for a suggestion.",
                    value: $c.config.conversation.automaticSuggestions)
      Divider()
      SettingSwitch("Continue while typing", "The model receives single-line drafts.",
                    value: $c.config.conversation.continueWhileTyping)
      if automatic {
        Divider()
        SettingSwitch("Prepare recent replies", c.config.usesLocalModel
                      ? "Use messages already read to prepare up to eight replies on this Mac. Replies expire after five minutes."
                      : "Let \(c.config.provider.title) finish pending replies when you switch apps. Keep up to eight for five minutes.",
                      value: $c.config.conversation.prepareRecentReplies)
        Divider()
        SettingSwitch("Instant suggestions",
                      custom ? "Custom styles require a model." : "Suggest common replies and endings without running a model.",
                      value: $c.config.conversation.instantSuggestions).disabled(custom)
      }
    }
    SettingsCard {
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
        SettingsHint("Included in model requests.").padding(.vertical, 10)
      }
      Divider()
      SettingSwitch("Match my writing style",
                    value: $c.config.conversation.matchMyStyle)
    }
    if automatic {
      SettingsCard {
        DisclosureGroup("Timing", isExpanded: $timing) {
          VStack(alignment: .leading, spacing: 0) {
            if c.config.usesLocalModel {
              DelayRow("Delay before suggesting", $c.config.conversation.localEmptyDelay, [0] + pauses)
              DelayRow("Delay after typing", $c.config.conversation.localTypingDelay, pauses)
            } else {
              if c.config.conversation.instantSuggestions && !custom {
                DelayRow("Delay before suggesting", $c.config.conversation.emptyEditorDelay, [0] + pauses)
                DelayRow("Delay after typing", $c.config.debounceSeconds, pauses)
              } else {
                DelayRow("Delay before requesting", $c.config.debounceSeconds, pauses)
              }
              DelayRow("Minimum request interval", $c.config.minimumRequestIntervalSeconds, [2, 3, 5, 10, 15, 30, 60, 120])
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
    if c.config.provider != .codex { return "\(c.config.provider.title) supports text only in Autospeak." }
    if c.config.conversation.historyMinutes != 0 { return "Set Message history to “Visible only” to include images." }
    return "Codex receives the image. It may contain sensitive details."
  }

  var body: some View {
    SettingsCard("Message context") {
      SettingRow("Message history", "Time range to include in each request.") {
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
            ), format: .number).labelsHidden().frame(width: 92).textFieldStyle(.roundedBorder).accessibilityLabel("Minutes of message context")
            Stepper("Minutes of message context", value: $c.config.conversation.historyMinutes, in: 1...10_080).labelsHidden()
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
      if c.config.conversation.historyMinutes > 0 {
        Divider()
        SettingSwitch("Include visible messages without timestamps", "Use the time each message first appeared.",
                      value: $c.config.conversation.includeUndatedVisible)
      }
      Divider()
      DelayRow("Check for changes", $c.config.conversation.refreshSeconds, [0.75, 1.5, 3, 5, 10, 30])
    }
    SettingsHint("Up to 512 messages loaded by the chat app.")
    SettingsCard("More Details") {
      SettingSwitch("Include an image of incoming messages", imageNote, value: Binding(
        get: { c.config.includesDetailsImage }, set: { c.config.attachScreenshotForDetails = $0 }
      )).disabled(c.config.provider != .codex || c.config.conversation.historyMinutes != 0)
    }
    SettingsCard("Memory") {
      SettingRow("Chat history and cached replies", "Clears local copies only. Providers may keep past requests.") {
        Button("Clear Memory", action: session.clear)
      }
    }
  }
}
