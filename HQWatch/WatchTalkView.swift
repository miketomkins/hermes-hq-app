// [voice-surfaces] One page per bot (the Digital Crown moves between them), each a full-screen talk button: tap to
// talk, tap again to send, tap while it answers to stop.

import SwiftUI

struct WatchTalkView: View {
    @Bindable var model: WatchVoiceModel

    var body: some View {
        if model.agents.isEmpty {
            ContentUnavailableView {
                Label("No Bots", systemImage: "waveform")
            } description: {
                Text(model.signedIn
                     ? "On your iPhone, turn on Show on Apple Watch in a bot’s Bot Info."
                     : "Open HQ on your iPhone and sign in.")
            }
        } else {
            TabView(selection: Binding(get: { model.selectedAgent?.profile ?? "" }, set: { model.selected = $0 })) {
                ForEach(model.agents) { agent in
                    WatchTalkPage(model: model, agent: agent)
                        .tag(agent.profile)
                }
            }
            .tabViewStyle(.verticalPage)
            // Moving to another bot mid-turn would talk to the wrong one.
            .disabled(model.phase != .idle && !isFailed)
        }
    }

    private var isFailed: Bool { if case .failed = model.phase { true } else { false } }
}

struct WatchTalkPage: View {
    @Bindable var model: WatchVoiceModel
    let agent: WatchAgent

    private var isMine: Bool { model.selectedAgent?.profile == agent.profile }
    private var phase: WatchVoiceModel.Phase { isMine ? model.phase : .idle }

    var body: some View {
        VStack(spacing: 6) {
            Text(agent.name).font(.headline).lineLimit(1)
            Button { model.tapped(agent) } label: {
                ZStack {
                    Circle().fill(tint.gradient)
                    Image(systemName: symbol).font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
                        .symbolEffect(.variableColor.iterative, isActive: phase == .listening || phase == .speaking)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(buttonLabel)
            Text(caption).font(.footnote).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 4)
    }

    private var tint: Color {
        switch phase {
        case .listening: .red
        case .failed: .orange
        default: .accentColor
        }
    }

    private var symbol: String {
        switch phase {
        case .idle, .failed: "mic.fill"
        case .listening: "arrow.up"
        case .sending, .thinking: "ellipsis"
        case .speaking: "stop.fill"
        }
    }

    private var buttonLabel: String {
        switch phase {
        case .idle, .failed: "Talk to \(agent.name)"
        case .listening: "Send"
        case .sending, .thinking, .speaking: "Stop"
        }
    }

    private var caption: String {
        switch phase {
        case .idle: "Tap to talk"
        case .listening: "Listening… Tap to send."
        case .sending: "Sending…"
        case .thinking: model.heard.isEmpty ? "Thinking…" : model.heard
        case .speaking: model.reply.isEmpty ? model.heard : model.reply
        case .failed(let message): message
        }
    }
}
