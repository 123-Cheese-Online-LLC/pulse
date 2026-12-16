import SwiftUI


private enum PanelTab { case monitor, clocks }

struct PopoverView: View {
    @ObservedObject var model: MonitorModel
    @ObservedObject private var updater = Updater.shared
    var panelSize = CGSize(width: 340, height: 560)
    private var compact: Bool { panelSize.height < 500 }
    @State private var tab: PanelTab = .monitor
    @State private var tabSwitchCount = 0
    @Namespace private var tabSwitch
    @State private var newClockLabel = ""
    @State private var customMinutes = ""
    @State private var livePulse = false
    @State private var quitCandidate: AppUsage?
    @State private var showInfo = false
    @State private var showTip = false
    @State private var showAddKeys = false
    @AppStorage("claudeOnboardingDone") private var claudeOnboardingDone = false
    @AppStorage("autoUpdate") private var autoUpdate = true
    private var claudeNeedsConnect: Bool { model.accountUsage.first { $0.id == "claude" }?.limiting == nil }
    @AppStorage("panelPinned") private var panelPinned = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var spring: Animation? { reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.14) }
    private var tabSpring: Animation? { reduceMotion ? nil : .spring(duration: 0.36, bounce: 0.2) }
    private var reveal: AnyTransition { reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)) }
    private var tabTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity, removal: .opacity.combined(with: .scale(scale: 0.985)))
    }
    private var isCPU: Bool { model.selectedMetric == .cpu }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.55)
            ZStack {
                if tab == .monitor {
                    monitorContent.transition(tabTransition)
                } else {
                    clockContent.transition(tabTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: tab)
            Divider().opacity(0.55)
            footer
        }
        .frame(width: panelSize.width, height: panelSize.height)
        .background(PanelGlass())
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .tint(.primary)
    }

    private var monitorContent: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    resourceChart(.cpu)
                    Divider().frame(height: 86)
                    resourceChart(.memory)
                }
                .glassReveal(order: 0, animate: tabSwitchCount > 0)
                accountSummary
                    .glassReveal(order: 1, animate: tabSwitchCount > 0)
                if !claudeOnboardingDone && claudeNeedsConnect {
                    claudeOnboarding.glassReveal(order: 2, animate: tabSwitchCount > 0)
                }
                if updater.state != .idle {
                    updateRow.glassReveal(order: 2, animate: tabSwitchCount > 0)
                }
            }.padding(.horizontal, 16).padding(.vertical, 8)
            Divider().opacity(0.55)
            ScrollViewReader { proxy in
              ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    guidance
                        .glassReveal(order: 2, animate: tabSwitchCount > 0)
                    apps.id("apps-top")
                        .glassReveal(order: 3, animate: tabSwitchCount > 0)
                    if let selected = model.selectedApp { detail(selected).id("app-detail").transition(reveal) }
                    else if model.selectedAppID != nil {
                        Text("This app is no longer running.").font(.callout).foregroundStyle(.secondary)
                    }
                    if model.selectedApp == nil, let message = model.message { messageRow(message) }
                    if showInfo { information.transition(reveal) }
                }.padding(.horizontal, 16).padding(.vertical, 7)
                  .animation(spring, value: model.selectedAppID)
                  .animation(spring, value: showInfo)
              }.onChange(of: model.selectedAppID) { _, value in
                  withAnimation(spring) {
                      if value != nil { proxy.scrollTo("app-detail", anchor: .bottom) }
                      else { proxy.scrollTo("apps-top", anchor: .top) }
                  }
              }
            }
        }
    }

    /// Update available / in progress / result. Plain words; the friend using this may never open Terminal.
    private var updateRow: some View {
        HStack(alignment: .center, spacing: 8) {
            switch updater.state {
            case .available:
                Text("A new version of Pulse is ready.").font(.system(size: 11))
                Spacer(minLength: 0)
                Button("Update") { updater.install() }.controlSize(.small)
            case .updating:
                ProgressView().controlSize(.small)
                Text("Updating… Pulse will restart in about a minute.").font(.system(size: 11))
                Spacer(minLength: 0)
            case .upToDate, .failed:
                Text({ if case .failed(let why) = updater.state { return why }; return "Pulse is up to date." }())
                    .font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { updater.dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss")
            case .idle: EmptyView()
            }
        }.padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private func messageRow(_ message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(message).font(.system(size: 11))
            Spacer(minLength: 0)
            if let stuck = model.stuckApp {
                Button("Force Quit") { model.forceQuit(stuck) }.controlSize(.small).tint(.red)
            }
            Button { model.message = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss message")
        }.padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var header: some View {
        HStack(spacing: 8) {
            tabToggle
            Spacer()
            HStack(spacing: 5) {
                Circle()
                    .fill(model.snapshot == nil ? Color.secondary : Color(red: 0.2, green: 0.9, blue: 0.4))
                    .frame(width: 6, height: 6)
                    .shadow(color: model.snapshot == nil ? .clear : Color(red: 0.2, green: 0.9, blue: 0.4).opacity(0.7), radius: 3)
                    .opacity(model.snapshot == nil || reduceMotion ? 1 : (livePulse ? 0.55 : 1))
                    .onAppear {
                        guard !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                            livePulse = true
                        }
                    }
                Text(model.snapshot == nil ? "CONNECTING" : "LIVE").font(.system(size: 9, weight: .medium, design: .monospaced)).tracking(1.3)
            }.foregroundStyle(.secondary).accessibilityElement(children: .combine)
            Button { panelPinned.toggle() } label: {
                Image(systemName: panelPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12)).foregroundStyle(panelPinned ? .primary : .secondary)
                    .animation(spring, value: panelPinned)
            }.buttonStyle(.plain)
             .help(panelPinned ? "Pinned · stays open when switching apps" : "Pin to keep open")
             .accessibilityLabel(panelPinned ? "Unpin panel" : "Pin panel")
            Menu {
                Picker("Menu bar", selection: $model.menuReadout) {
                    Text("CPU").tag("cpu")
                    Text("Memory").tag("memory")
                    Text("CPU + Memory").tag("both")
                }
                Divider()
                Button(model.loginEnabled ? "✓ Launch at login" : model.loginNeedsApproval ? "Launch at login · approval required" : "Launch at login") { model.toggleLogin() }
                Button(model.showUnits ? "✓ Show cores and GB" : "Show cores and GB") { model.showUnits.toggle() }
                Button(autoUpdate ? "✓ Update automatically" : "Update automatically") { autoUpdate.toggle() }
                Button(showInfo ? "Hide how readings work" : "How readings work") { showInfo.toggle() }
                Button("Token usage at API prices…") { model.showTokenCost() }
                Button("Check for updates") { updater.check(manual: true) }
                Divider()
                Button("Quit Pulse", role: .destructive) { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)).foregroundStyle(.secondary) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 26)
            .accessibilityLabel("Pulse settings")
        }.padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var tabToggle: some View {
        let hasActiveClock = model.clocks.contains(where: \.isRunning)
        let hasExpiredClock = model.clocks.contains { $0.isExpired(at: model.clockNow) }
        return HStack(spacing: 2) {
            tabButton(.monitor, icon: "waveform.path", label: "System monitor", dotColor: nil)
            tabButton(.clocks, icon: "clock", label: "Timers and stopwatch",
                      dotColor: tab == .monitor && (hasExpiredClock || hasActiveClock) ? (hasExpiredClock ? .orange : .teal) : nil)
        }
        .padding(2)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
                .overlay(Capsule().fill(Color.primary.opacity(0.05)))
        )
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(colors: [Color.primary.opacity(0.2), Color.primary.opacity(0.06)],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 0.5
            )
        )
    }

    private func tabButton(_ target: PanelTab, icon: String, label: String, dotColor: Color?) -> some View {
        let selected = tab == target
        return Button {
            guard tab != target else { return }
            tabSwitchCount += 1
            withAnimation(tabSpring) { tab = target }
        } label: {
            ZStack {
                if selected {
                    Capsule()
                        .fill(.thinMaterial)
                        .overlay(Capsule().fill(Color.primary.opacity(0.11)))
                        .overlay(
                            Capsule().strokeBorder(
                                LinearGradient(colors: [Color.primary.opacity(0.28), Color.primary.opacity(0.05)],
                                               startPoint: .top, endPoint: .bottom),
                                lineWidth: 0.5
                            )
                        )
                        .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
                        .matchedGeometryEffect(id: "activeTab", in: tabSwitch)
                }
                Image(systemName: icon)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .overlay(alignment: .topTrailing) {
                        if let dotColor {
                            Circle().fill(dotColor).frame(width: 4, height: 4).offset(x: 3, y: -2)
                        }
                    }
            }
            .frame(width: 28, height: 22)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func resourceChart(_ metric: MonitorModel.Metric) -> some View {
        let cpu = metric == .cpu
        let values = cpu ? model.cpuHistory.values : model.memoryHistory.values
        // Units mode: the same reading as cores or GB, with the ceiling beside it ("3.1 of 10 cores").
        let total = cpu ? Double(model.cores) : model.memoryTotalGB
        let value = values.last.map { model.showUnits ? String(format: "%.1f", $0 / 100 * total) : "\(Int($0.rounded()))%" } ?? "—"
        let ceiling = model.showUnits ? (cpu ? "of \(model.cores) cores" : "of \(Int(total.rounded())) GB") : nil
        return Button { model.selectedMetric = metric } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(cpu ? "CPU" : "Memory").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(model.selectedMetric == metric ? .primary : .secondary)
                    Spacer(minLength: 0)
                    if model.selectedMetric == metric { SelectedPulse(color: cpu ? .teal : .blue) }
                }.foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(value).font(.system(size: 24, weight: .medium)).monospacedDigit()
                    if let ceiling { Text(ceiling).font(.system(size: 10)).foregroundStyle(.secondary) }
                }
                Sparkline(values: values, isCPU: cpu, replay: model.panelOpens, pressure: cpu ? 0 : model.pressure,
                          top: model.showUnits ? (cpu ? "\(model.cores)" : "\(Int(total.rounded()))G") : nil).id(model.panelOpens).frame(height: compact ? 32 : 44)
                Text(cpu ? "Whole CPU · last 2 min" : "Pressure: \(model.pressureText)")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain)
         .help(cpu ? "Show apps ranked by CPU" : "Show apps ranked by memory")
         .accessibilityLabel("\(cpu ? "CPU" : "Memory"), \(value) \(ceiling ?? ""). Show apps using the most.")
    }

    private func stat(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 11, weight: .medium)).monospacedDigit()
        }
    }

    /// One-time first-run card: exact Claude limits need a Claude Code login.
    private var claudeOnboarding: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Connect Claude for exact limits").font(.system(size: 11, weight: .semibold))
            Text("Sign in to Claude Code once and Pulse shows your 5-hour and weekly %. Until then it shows tokens used.")
                .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open Terminal") { model.connectClaude(); claudeOnboardingDone = true }.controlSize(.small)
                Button("Not now") { claudeOnboardingDone = true }.controlSize(.small).buttonStyle(.borderless)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
         .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Every connected AI tool as a tile; tap to pin up to three to the menu bar.
    private var accountSummary: some View {
        VStack(alignment: .leading, spacing: 4) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(model.accountUsage) { provider in providerTile(provider) }
                addTile
            }
            if claudeNeedsConnect && claudeOnboardingDone {
                Button("Connect Claude for exact %") { model.connectClaude() }.buttonStyle(.link).font(.system(size: 10))
            }
        }.padding(.top, 2)
    }

    private func providerTile(_ provider: ProviderUsage) -> some View {
        let isPinned = model.pinned.contains(provider.id)
        let reduce = reduceMotion
        return Button { model.togglePin(provider.id) } label: {
            HStack(spacing: 5) {
                Image(nsImage: providerDial(provider.id, used: provider.limiting?.usedPercent))
                    .resizable().frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(provider.name).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1)
                    // The caption names the limit behind the number, e.g. "83% 5h".
                    (Text(provider.valueText).font(.system(size: 11, weight: .medium))
                     + Text(provider.valueCaption.map { " " + $0 } ?? "").font(.system(size: 9)).foregroundColor(.secondary))
                        .monospacedDigit().lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(5).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(isPinned ? 0.09 : 0.03), in: RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .topTrailing) {
                if isPinned {
                    Image(systemName: "pin.fill").font(.system(size: 7)).foregroundStyle(.secondary).padding(4)
                        .transition(reduce ? .opacity : .scale(scale: 0.2).combined(with: .opacity))
                }
            }
            .animation(reduce ? nil : .spring(duration: 0.35, bounce: 0.45), value: isPinned)
            .contentShape(Rectangle())
            // A small bounce whenever this tile is pinned or unpinned.
            .keyframeAnimator(initialValue: 1.0, trigger: isPinned) { content, scale in
                content.scaleEffect(reduce ? 1 : scale)
            } keyframes: { _ in
                SpringKeyframe(0.93, duration: 0.09)
                SpringKeyframe(1.04, duration: 0.14, spring: .bouncy)
                SpringKeyframe(1.0, duration: 0.2, spring: .smooth)
            }
        }.buttonStyle(.plain)
         .help(provider.summary + (isPinned ? "\nClick to unpin from the menu bar" : model.pinned.count < 3 ? "\nClick to pin to the menu bar" : "\nUnpin another tool to pin this one (max 3)"))
         .accessibilityLabel("\(provider.name), \(provider.valueText) \(provider.valueCaption ?? ""). \(isPinned ? "Pinned" : "Not pinned")")
    }

    private var addTile: some View {
        Button { showAddKeys.toggle() } label: {
            Label("Add", systemImage: "plus").font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
         .help("AI tools Pulse can show")
         .popover(isPresented: $showAddKeys, arrowEdge: .bottom) { AddKeysView(model: model) }
    }

    private var needsAttention: Bool {
        model.pressure == 2 || model.pressure == 4 || (model.snapshot?.cpu ?? 0) >= 85
    }

    private var clockContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                clockLauncher
                    .glassReveal(order: 0, animate: true)
                if model.clocks.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "clock")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(.tertiary)
                        Text("No active clocks")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("Start a stopwatch or timer above, or let Codex and Claude track time via MCP.")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 230)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 42)
                    .glassReveal(order: 1, animate: true)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("ACTIVE CLOCKS").tracking(1.3)
                            Spacer()
                            Button("Clear") { model.clearClocks() }
                                .buttonStyle(.plain)
                        }
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .glassReveal(order: 1, animate: true)
                        ForEach(Array(model.clocks.enumerated()), id: \.element.id) { index, clock in
                            clockCard(clock)
                                .glassReveal(order: min(index + 2, 6), animate: true)
                        }
                    }
                    .animation(spring, value: model.clocks.map(\.id))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
    }

    private var clockLauncher: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    model.startStopwatch(label: newClockLabel)
                    newClockLabel = ""
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stopwatch").foregroundStyle(Color.teal)
                        Text("Stopwatch")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.teal.opacity(0.28), lineWidth: 0.5))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain)
                ForEach([5, 15, 30], id: \.self) { mins in
                    Button {
                        model.startTimer(minutes: Double(mins), label: newClockLabel)
                        newClockLabel = ""
                    } label: {
                        Text("\(mins)m")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .frame(width: 40, height: 26)
                            .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.blue.opacity(0.22), lineWidth: 0.5))
                            .contentShape(RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain)
                     .help("Start \(mins)-minute timer")
                }
            }
            HStack(spacing: 6) {
                TextField("Label (optional)", text: $newClockLabel)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                TextField("Min", text: $customMinutes)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 42)
                    .padding(.horizontal, 6).padding(.vertical, 5)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    .onSubmit { startCustomTimer() }
                Button("Start") { startCustomTimer() }
                    .controlSize(.small)
                    .disabled((Double(customMinutes.trimmingCharacters(in: .whitespaces)) ?? 0) <= 0)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }

    private func startCustomTimer() {
        guard let mins = Double(customMinutes.trimmingCharacters(in: .whitespaces)), mins > 0 else { return }
        model.startTimer(minutes: mins, label: newClockLabel)
        newClockLabel = ""
        customMinutes = ""
    }

    private func clockCard(_ clock: ClockEntry) -> some View {
        let expired = clock.isExpired(at: model.clockNow)
        let accent: Color = expired ? .orange : (clock.isTimer ? .blue : .teal)
        let subtitle: String = {
            if expired { return "Overtime" }
            if !clock.isRunning { return "Paused" }
            if clock.isTimer, let dur = clock.durationSeconds { return "\(formatClockDuration(dur)) timer" }
            return "Running"
        }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: clock.isTimer ? "timer" : "stopwatch")
                    .font(.system(size: 12))
                    .foregroundStyle(clock.isRunning || expired ? accent : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(clock.label).font(.system(size: 11, weight: .medium)).lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(expired ? Color.orange : clock.isRunning ? accent.opacity(0.85) : Color.secondary)
                }
                Spacer(minLength: 4)
                Text(clock.readout(at: model.clockNow))
                    .font(.system(size: 17, weight: .medium, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(expired ? Color.orange : clock.isRunning ? Color.primary : Color.secondary)
            }
            HStack(spacing: 8) {
                Button { model.toggleClockPause(clock.id) } label: {
                    Label(clock.isRunning ? "Pause" : "Resume", systemImage: clock.isRunning ? "pause.fill" : "play.fill")
                        .font(.system(size: 10))
                }.controlSize(.small)
                if clock.isRunning {
                    Button { model.lapClock(clock.id) } label: {
                        Label("Lap", systemImage: "flag").font(.system(size: 10))
                    }.controlSize(.small)
                }
                Spacer()
                Button { model.deleteClock(clock.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain)
                 .help("Turn off")
                 .accessibilityLabel("Turn off \(clock.label)")
            }
            if !clock.laps.isEmpty {
                Divider().opacity(0.4)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(clock.laps.suffix(4).enumerated()), id: \.offset) { _, lap in
                        HStack {
                            Text(lap.label).lineLimit(1)
                            Spacer()
                            Text(formatClockDuration(lap.elapsedSeconds)).monospacedDigit()
                        }
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(10)
        .background(
            (clock.isRunning || expired ? accent.opacity(expired ? 0.1 : 0.06) : Color.primary.opacity(0.04)),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
            clock.isRunning || expired ? accent.opacity(expired ? 0.38 : 0.24) : Color.primary.opacity(0.08),
            lineWidth: 0.5
        ))
    }

    private var guidance: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: needsAttention ? "exclamationmark.circle" : "checkmark.circle")
                .font(.system(size: 12)).foregroundStyle(needsAttention ? Color.orange : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.headline).font(.system(size: 11, weight: .medium))
                if needsAttention {
                    Text(model.advice).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }.help(model.advice).frame(maxWidth: .infinity, alignment: .leading)
         .padding(.top, 6)     // breathing room below the AI tiles
         .padding(.bottom, 8)  // breathing room before the app list
    }

    private var apps: some View {
        VStack(spacing: 2) {
            HStack {
                Text("USING THE MOST").tracking(1.3)
                Spacer()
                Text(isCPU ? "% CPU" : "MEMORY").tracking(0.8)
            }.font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundStyle(.secondary).padding(.bottom, 4)
            if model.snapshot?.processError == true {
                Text("Process readings aren’t available. Open Activity Monitor for details.").font(.callout).foregroundStyle(.secondary)
            } else if model.sortedApps.isEmpty {
                Text("Reading running apps…").font(.callout).foregroundStyle(.secondary).padding(.vertical, 25)
            } else {
                ForEach(Array(model.sortedApps.prefix(5))) { app in
                    Button { model.selectedAppID = model.selectedAppID == app.id ? nil : app.id } label: {
                        HStack(spacing: 10) {
                            Image(nsImage: model.icon(for: app)).resizable().scaledToFit().frame(width: 18, height: 18).saturation(0)
                            Text(app.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(isCPU ? String(format: "%.1f", app.cpu) : formatBytes(app.memory))
                                .font(.system(size: 11, design: .monospaced)).monospacedDigit().foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.tertiary)
                        }.padding(.horizontal, 4).padding(.vertical, 4)
                            .contentShape(Rectangle())
                            .background(model.selectedAppID == app.id ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(RowButtonStyle())
                    .accessibilityLabel("\(app.name), \(isCPU ? String(format: "%.1f percent CPU", app.cpu) : formatBytes(app.memory)). Show details")
                }
            }
            Text(isCPU ? "App CPU: 100% = one core. Helpers are grouped." : "Physical footprint · app helpers are grouped.")
                .font(.system(size: 9)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
        }
    }

    private func detail(_ app: AppUsage) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { model.selectedAppID = nil } label: {
                Label("Back to apps", systemImage: "chevron.left").font(.system(size: 11))
            }.buttonStyle(.plain).foregroundStyle(.secondary)
            Text(app.name).font(.system(size: 13, weight: .semibold))
            HStack {
                stat("CPU", value: String(format: "%.1f%%", app.cpu))
                Spacer()
                stat("Memory", value: formatBytes(app.memory))
                Spacer()
                stat("Processes", value: String(app.pids.count))
            }
            Text("PID \(app.pids.sorted().prefix(8).map(String.init).joined(separator: ", "))\(app.pids.count > 8 ? " + more" : "")")
                .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
            if quitCandidate?.id == app.id {
                // Inline confirm: alerts don't reliably appear over a borderless menu-bar panel.
                let finder = model.stopAction(app) == .relaunchFinder
                HStack {
                    Text(finder ? "Relaunch Finder?" : "Quit \(app.name)?").font(.system(size: 11, weight: .medium))
                    Spacer()
                    Button("Cancel") { quitCandidate = nil }.controlSize(.small)
                    if finder {
                        Button("Relaunch") { model.quit(app); quitCandidate = nil }.controlSize(.small)
                            .help("Finder quits and macOS opens it again. Your files aren't affected.")
                    } else {
                        Button("Quit") { model.quit(app); quitCandidate = nil }.controlSize(.small)
                        Button("Force Quit") { model.forceQuit(app); quitCandidate = nil }.controlSize(.small).tint(.red)
                            .help("Stops it immediately. Unsaved work is lost.")
                    }
                }
            } else {
            HStack {
                if model.runningApp(for: app) != nil {
                    Button("Show app") { model.openApp(app) }.controlSize(.small)
                }
                // Always shown so it never looks missing; disabled with the reason when stopping isn't safe.
                let action = model.stopAction(app)
                Button(action == .relaunchFinder ? "Relaunch Finder…" : "Quit \(app.name)…") { quitCandidate = app }.controlSize(.small)
                    .disabled({ if case .blocked = action { return true }; return false }())
                    .help({
                        switch action {
                        case .app: return "Ask \(app.name) to quit"
                        case .relaunchFinder: return "Finder can't stay closed; this restarts it"
                        case .process: return "Background process you own. Stopping it is safe; macOS restarts it if needed."
                        case .blocked(let reason): return reason
                        }
                    }())
                Spacer()
                // Guidance stays one click away instead of always taking space.
                Button { showTip.toggle() } label: {
                    Image(systemName: "questionmark.circle").font(.system(size: 14)).foregroundStyle(.secondary)
                }.buttonStyle(.plain)
                 .accessibilityLabel("Tips for this app")
                 .popover(isPresented: $showTip, arrowEdge: .bottom) {
                    Text(app.appPath == nil ? "This is a background process. Inspect it in Activity Monitor before taking action." : "If you don’t need this app, save your work before quitting. Closing unused windows can also reduce its workload.")
                        .font(.system(size: 11)).frame(width: 220).fixedSize(horizontal: false, vertical: true).padding(10)
                 }
            }
            }
            if let message = model.message { messageRow(message) }
        }.padding(12).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(model.accountUsage) { provider in Text(provider.summary) }
            Text("Allowance guidance: conserve at 80%; pause optional work at 95%. These are advisory thresholds.")
            Text("A small window into your Mac").font(.system(size: 12, weight: .semibold))
            Text("Updates every 3 seconds. History starts when Pulse opens and stays in memory. CPU above 100% for an app means it’s using more than one core. Memory is estimated from macOS counters. App memory uses macOS physical footprint, including compressed allocations. Helpers are grouped; compare with their combined Activity Monitor rows. CPU samples cover a 3-second interval, so refresh timing can differ. Suggestions reflect the current sample, not a diagnosis.")
            Text("\(model.snapshot?.skipped ?? 0) processes could not be read. macOS restricts some process details. All readings stay on this Mac.")
        }.font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack {
            Button { model.openActivityMonitor() } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.up.right.square")
                    Text("Open Activity Monitor")
                }.font(.system(size: 11, weight: .medium))
            }.buttonStyle(.plain).keyboardShortcut("a", modifiers: .command)
            Spacer()
            Text("EVERY 3s").font(.system(size: 8, design: .monospaced)).tracking(0.7).foregroundStyle(.secondary)
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }
}

/// Staggered amorphous-glass resolve: each section blurs into focus on a spring after a short offset.
private struct GlassReveal: ViewModifier {
    let order: Int
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        let visible = !animate || reduceMotion || shown
        content
            .opacity(visible ? 1 : 0)
            .blur(radius: visible ? 0 : 7)
            .scaleEffect(visible ? 1 : 0.975)
            .offset(y: visible ? 0 : 4)
            .onAppear {
                guard animate, !reduceMotion, !shown else { return }
                withAnimation(.spring(duration: 0.38, bounce: 0.14).delay(Double(order) * 0.05)) {
                    shown = true
                }
            }
    }
}

private extension View {
    func glassReveal(order: Int, animate: Bool) -> some View {
        modifier(GlassReveal(order: order, animate: animate))
    }
}

private struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct Sparkline: View {
    let values: [Double]
    let isCPU: Bool
    var replay = 0
    var pressure = 0      // memory pressure: 2 = warning, 4 = critical
    var top: String? = nil // units mode: the ceiling label (cores or GB) instead of 100%
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var progress: CGFloat = 0
    /// CPU goes orange at 85%. Memory is judged by pressure, not %: macOS keeps RAM full on purpose.
    private var color: Color {
        isCPU ? ((values.last ?? 0) >= 85 ? .orange : .teal) : pressure == 4 ? .red : pressure == 2 ? .orange : .blue
    }
    var body: some View {
        HStack(spacing: 4) {
            scale.frame(width: 24)
            plot
        }
        .font(.system(size: 8)).monospacedDigit().foregroundStyle(.secondary)
        .onAppear { draw() }
        .onChange(of: values.isEmpty) { _, empty in if !empty { draw() } }
        // The panel is reused between opens, so redraw the line each time it opens.
        .onChange(of: replay) { _, _ in
            guard !reduceMotion else { return }
            progress = 0
            DispatchQueue.main.async { draw() }
        }
        .onChange(of: reduceMotion) { _, reduce in if reduce { progress = 1 } }
    }
    /// Scale labels sitting on the 100 / 50 / 0 gridlines.
    private var scale: some View {
        GeometryReader { geometry in
            ForEach([100, 50, 0], id: \.self) { (percent: Int) in
                let y: CGFloat = 3 + CGFloat(100 - percent) / 100 * (geometry.size.height - 6)
                Text(label(percent)).position(x: geometry.size.width / 2, y: y)
            }
        }
    }

    private func label(_ percent: Int) -> String {
        guard percent != 0 else { return "0" }
        guard let top, let n = Double(top.filter { $0.isNumber || $0 == "." }) else { return "\(percent)%" }
        let suffix = top.hasSuffix("G") ? "G" : ""
        return percent == 100 ? top : "\(n / 2 == (n / 2).rounded() ? String(Int(n / 2)) : String(format: "%.1f", n / 2))\(suffix)"
    }

    private var plot: some View {
        let shown: CGFloat = reduceMotion ? 1 : progress
        return ZStack {
            GridLines().stroke(.secondary.opacity(0.2), style: StrokeStyle(lineWidth: 0.5, dash: [2, 4]))
            // Shading below the line reads as a fill level, e.g. 83% ≈ mostly full.
            HistoryLine(values: values, closed: true).fill(color.opacity(0.15)).opacity(shown)
            HistoryLine(values: values).trim(from: 0, to: shown)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
    }

    private func draw() {
        guard !values.isEmpty else { return }
        if reduceMotion { progress = 1 }
        else { withAnimation(.easeOut(duration: 0.45)) { progress = 1 } }
    }
}

/// Marks the chart that ranks the app list: a bright colored dot with a ring.
/// Static on purpose: a looping animation would redraw the panel every frame.
private struct SelectedPulse: View {
    let color: Color
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .overlay(Circle().stroke(color.opacity(0.4), lineWidth: 1.5).frame(width: 12, height: 12))
            .padding(.trailing, 2)
            .accessibilityHidden(true)
    }
}

private struct GridLines: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for fraction in [0.0, 0.5, 1.0] {
            let y = 3 + fraction * (rect.height - 6)
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: rect.width, y: y))
        }
        return path
    }
}

private struct HistoryLine: Shape {
    let values: [Double]
    var closed = false // Close down to the 0 gridline for area shading.
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for (index, value) in values.enumerated() {
            let x = 2 + (rect.width - 4) * CGFloat(index) / CGFloat(max(1, values.count - 1))
            let y = 3 + (rect.height - 6) * (1 - CGFloat(min(100, max(0, value))) / 100)
            if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        if closed, let last = path.currentPoint, !values.isEmpty {
            path.addLine(to: CGPoint(x: last.x, y: rect.height - 3))
            path.addLine(to: CGPoint(x: 2, y: rect.height - 3))
            path.closeSubpath()
        }
        return path
    }
}

private struct PanelGlass: NSViewRepresentable {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func makeNSView(context: Context) -> NSVisualEffectView { NSVisualEffectView() }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.backgroundColor = reduceTransparency ? NSColor.windowBackgroundColor.cgColor : nil
    }
}

/// Admin API keys for month-to-date spend. Gemini CLI, Copilot, Claude and Codex are detected automatically.
struct AddKeysView: View {
    @ObservedObject var model: MonitorModel
    @State private var openAI = ""
    @State private var anthropic = ""
    @State private var status: String?
    @State private var saved: Set<String> = []
    @State private var showKeys = false
    @State private var showNeon = false
    @State private var neonKey = ""
    @State private var appURLs: [String: URL] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI tools").font(.system(size: 12, weight: .semibold))
            Text("Pulse finds most of these on its own.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach(["claude", "codex", "cursor", "antigravity", "neon", "gemini", "copilot"], id: \.self) { toolRow($0) }
            Divider().padding(.vertical, 2)
            DisclosureGroup(isExpanded: $showKeys) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("OpenAI and Anthropic admin keys show a company's API spend; most people skip them. Keys stay in your Keychain.")
                        .font(.system(size: 10)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    keyField("openai", "OpenAI admin key (sk-admin-…)", $openAI)
                    keyField("anthropic", "Anthropic admin key (sk-ant-admin…)", $anthropic)
                    if showNeon || saved.contains("neon") { keyField("neon", "Neon API key (napi_…) · console.neon.tech → Account → API keys", $neonKey) }
                    keyButtons
                }.padding(.top, 6)
            } label: { Text("API keys").font(.system(size: 10)).foregroundStyle(.secondary) }
        }.textFieldStyle(.roundedBorder).font(.system(size: 11)).padding(12).frame(width: 320)
         .onAppear(perform: refresh)
    }

    /// One tool: a check when Pulse is reading it, otherwise what to do in plain words (with a button when one click fixes it).
    @ViewBuilder private func toolRow(_ id: String) -> some View {
        let reading = model.accountUsage.first { $0.id == id }.map { !$0.activeWindows.isEmpty || $0.localTokens != nil } ?? false
        let appURL = appURLs[id]
        HStack(spacing: 6) {
            Text(providerNames[id] ?? id).lineLimit(1).frame(width: 74, alignment: .leading)
            if reading {
                Label("Showing", systemImage: "checkmark").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
            } else {
                Text(id == "claude" ? "Sign in for exact limits" : id == "gemini" ? "Shows after you use Gemini CLI"
                     : id == "copilot" ? "Shows after you use Copilot" : id == "neon" ? (saved.contains("neon") ? "Key saved · no limit to show" : "Needs a Neon API key"): id == "antigravity" ? "Uses Antigravity CLI (agy) or IDE": id == "cursor" && appURL != nil ? "Connect to read your limit" : appURL == nil ? "Not installed" : "Open it and sign in")
                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if id == "claude" { Button("Connect") { model.connectClaude() }.controlSize(.small) }
                else if id == "neon", !saved.contains("neon") { Button("Add key") { showKeys = true; showNeon = true }.controlSize(.small) }
                else if id == "cursor", appURL != nil { Button("Connect") { model.connectCursor() }.controlSize(.small).help("macOS will ask to let Pulse use Cursor's Keychain entry. Choose Always Allow.") }
                else if let appURL { Button("Open") { NSWorkspace.shared.open(appURL) }.controlSize(.small) }
            }
        }.frame(minHeight: 22)
    }

    private var keyButtons: some View {
            HStack {
                if let status { Text(status).font(.system(size: 10)).foregroundStyle(.secondary) }
                Spacer()
                Button("Save") {
                    // Only fields with something typed are saved; an untouched field keeps its existing key.
                    let saved = [("openai", openAI), ("anthropic", anthropic), ("neon", neonKey)].filter { !$0.1.isEmpty }.map { model.saveKey($0.0, key: $0.1) }
                    status = saved.isEmpty ? "Nothing to save" : saved.allSatisfy { $0 } ? "Saved · appears within a minute" : "That doesn't look like a key"
                    openAI = ""; anthropic = ""; neonKey = ""
                    refresh()
                }.controlSize(.small).keyboardShortcut(.defaultAction)
            }
    }

    /// A saved key shows as "saved" with Remove; otherwise a field to paste one.
    @ViewBuilder private func keyField(_ provider: String, _ prompt: String, _ text: Binding<String>) -> some View {
        if saved.contains(provider) {
            HStack {
                Text("\(["openai": "OpenAI", "anthropic": "Anthropic", "neon": "Neon"][provider] ?? provider) key saved").foregroundStyle(.secondary)
                Spacer()
                Button("Remove") {
                    status = model.saveKey(provider, key: "") ? "Removed · tile goes within a minute" : "Couldn’t remove it"
                    refresh()
                }.controlSize(.small)
            }.frame(minHeight: 22)
        } else {
            SecureField(prompt, text: text)
        }
    }
    private func refresh() {
        saved = Set(["openai", "anthropic", "neon"].filter { model.hasKey($0) })
        appURLs = ["cursor": "com.todesktop.230313mzl4w4u92", "codex": "com.openai.codex"]
            .compactMapValues { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }
}
