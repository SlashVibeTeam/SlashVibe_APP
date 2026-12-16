import AppKit
import SlashVibeApplication
import SlashVibeInfrastructure
import SwiftUI
import UniformTypeIdentifiers

/// Buttons: a visual editor for `keymap.json` (layout see the Next device settings canvas NextKeys*, v3.1).
/// Mapping card: scope dropdown + "⋯" menu; table header; KEY3 · KEY2 · KEY1 (click, double-click, long press); combos in the file are listed read-only and can be deleted.
/// Combos can only be written in keymap.json (by hand or by the user's Agent), and the UI does not create them.
/// Mapping file card: what the current file changed, import (preview first, then replace the whole file), export, show in Finder, and the instructions to copy for the Agent.
/// When overriding a default position, the replaced core action is moved automatically to an empty slot, and a changed default cell can be restored individually.
struct SettingsButtonsChapter: View {
    @ObservedObject var keymap: KeymapCoordinator
    /// Decides only whether to point out which positions need Accessibility permission; editing is never restricted.
    let accessibilityGranted: Bool
    let openAccessibilitySettings: () -> Void
    /// Hand to the Settings page dialog for preview before import; after the user confirms, the whole file is replaced.
    var reviewImport: (KeymapImportReview) -> Void = { _ in }
    /// Edit the script at a position: the Settings page opens `KeymapScriptEditorDialog` in an in-app dialog.
    var editScript: (KeymapScriptEdit) -> Void = { _ in }
    /// One recording session per open recorder: holds keys back from other apps and pauses the dictation key (`AppServices.keymapRecordingShield`).
    let recordingShield: KeymapRecordingShield
    /// A hint line after the instructions copied for the Agent.
    @State private var copiedNote = false
    /// nil = all apps.
    @State private var scopeApp: String?
    /// One-shot message for import, export, or show-folder failure: plain language in head, raw error in technical details.
    private struct ImportMessage { let head: String; let detail: String? }
    @State private var importMessage: ImportMessage?
    /// Where the original action went when a default position was just overridden.
    @State private var movedNote: String?
    /// The dropdown currently open (the overlay style of the prototype NextKeysMenu, not the system menu).
    /// Dropdowns and the shortcut recorder are drawn on the window's menu layer (`SVMenuHost`), so a click anywhere outside them,
    /// the settings navigation included, closes them; `openMenu` follows the layer through the request's `onDismiss`.
    @State private var openMenu: KeymapMenuID?
    @Environment(\.svMenuHost) private var menuHost
    @State private var triggerFrames = KeymapTriggerFrames()
    /// The layer request this chapter put up last, taken down if the chapter leaves the screen while it is still showing.
    @State private var presentedRequest: UUID?
    /// After a keyboard-opened dropdown closes, focus returns to the cell that opened it.
    @State private var openedByKeyboard = false
    @FocusState private var focusedTrigger: KeymapMenuID?
    /// Column width of the 4-column grid: card width minus left/right inner padding 24 and 3 column gaps of 12, then divided into four equal parts (the red column lines of the prototype NextKeys).
    @State private var column: CGFloat = 160
    private var gap: CGFloat { nightScaled(12) }

    private var snapshot: KeymapSnapshot { keymap.snapshot }
    private var map: Keymap { snapshot.keymap }

    /// A position with a default action has been changed (globally or in any app).
    private var defaultsChanged: Bool {
        map.bindings.contains { binding in
            if Keymap.defaults[binding.trigger] != nil { return true }
            if case .builtin(let builtin) = binding.action { return builtin.core != nil }
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            VStack(spacing: 0) {
                toolbar.frame(height: nightScaled(52))
                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.Colors.divider).frame(height: 1) }
                fileStatus
                mappingTable
            }
            .padding(.horizontal, Theme.Spacing.xxl).padding(.bottom, Theme.Spacing.xs)
            .background(Theme.Colors.cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).stroke(Theme.Colors.cardBorder, lineWidth: 1))
            Text(AppCopy.kmFooter)
                .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.Spacing.xxl)
            // The key hints on the screen are drawn by the firmware with the default key layout and do not follow the mapping yet.
            if defaultsChanged {
                Text(AppCopy.kmScreenHintsDefault)
                    .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                    .padding(.horizontal, Theme.Spacing.xxl)
            }
            fileCard
        }
        .background(GeometryReader { proxy in
            Color.clear.preference(key: KeymapColumnWidthKey.self,
                                   value: max(0, (proxy.size.width - nightScaled(48) - nightScaled(36)) / 4))
        })
        .onPreferenceChange(KeymapColumnWidthKey.self) { column = $0 }
        .animation(.easeOut(duration: 0.16), value: snapshot)
        .onPreferenceChange(KeymapMenuFrameKey.self) { triggerFrames.byID = $0 }
        // keymap.json can change under an open popup (a hand edit, the user's Agent): its items and its cell may be gone.
        .onChange(of: snapshot) { _ in closeLayer() }
        .onDisappear {
            if let presentedRequest { menuHost?.dismiss(id: presentedRequest) }
        }
    }

    // MARK: - Dropdown toggle

    private func toggleMenu(_ id: KeymapMenuID, viaKeyboard: Bool) {
        if openMenu == id {
            closeLayer()
            return
        }
        let host = layerHost
        guard let frame = triggerFrame(id) else { return }
        let width: CGFloat = switch id {
        case .scope: max(frame.width, nightScaled(240))
        case .more: nightScaled(220)
        case .cell: nightScaled(280)
        }
        // Present first: replacing another open dropdown runs its onDismiss, which clears the previous openMenu.
        let label = menuLabel(id)
        let sections = menuSections(id, frame: frame)
        presentedRequest = host.present(anchor: frame, width: width, edge: id == .more ? .trailing : .leading, label: label,
                                        onDismiss: { menuClosed(id) }) { dismiss in
            KeymapMenuPanel(sections: sections, width: width, label: label, startsHighlighted: viaKeyboard,
                            select: { item in
                                dismiss()
                                item.action()
                            },
                            close: dismiss)
        }
        openedByKeyboard = viaKeyboard
        openMenu = id
    }

    /// The layer took the dropdown down (outside click, Esc, a selection, or another request replacing it).
    private func menuClosed(_ id: KeymapMenuID) {
        guard openMenu == id else { return }
        openMenu = nil
        if openedByKeyboard { focusedTrigger = id }
        openedByKeyboard = false
    }

    private func closeLayer() {
        if let presentedRequest { layerHost.dismiss(id: presentedRequest) }
    }

    /// Records the shortcut for one cell in a popup below it (`frame`, measured when its dropdown opened);
    /// a click outside or Esc cancels without saving.
    private func recordShortcut(_ trigger: KeymapTrigger, below frame: CGRect) {
        presentedRequest = ShortcutRecorder.present(on: layerHost, below: frame, initial: currentShortcut(trigger),
                                                    shield: recordingShield, openSettings: openAccessibilitySettings) { shortcut in
            assign(.steps([.shortcut(shortcut)]), to: trigger)
        }
    }

    /// Settings is always drawn inside `AppCanvas`, which owns the window's menu layer.
    private var layerHost: SVMenuHost {
        guard let menuHost else { preconditionFailure("SettingsButtonsChapter is drawn outside AppCanvas: no menu layer") }
        return menuHost
    }

    /// nil when the trigger has left the table (the file changed under it) before its frame was read: the dropdown does not open.
    private func triggerFrame(_ id: KeymapMenuID) -> CGRect? {
        guard let frame = triggerFrames.byID[id] else {
            SlashVibeLog.log("keymap dropdown \(id) not opened: its trigger is no longer laid out", category: .display, level: .warning)
            return nil
        }
        return frame
    }

    // MARK: - Scope and "⋯" menu

    private var toolbar: some View {
        HStack(spacing: gap) {
            Button { toggleMenu(.scope, viaKeyboard: false) } label: {
                HStack(spacing: Theme.Spacing.sm) {
                    if let scopeApp {
                        KeymapAppIcon(bundleID: scopeApp, size: 15)
                        Text(KeymapAppNames.name(for: scopeApp)).lineLimit(1)
                    } else {
                        Image(systemName: "square.grid.2x2").font(Typography.symbol(.caption))
                            .foregroundStyle(Theme.Colors.textSecondary)
                        Text(AppCopy.kmAllApps)
                    }
                    Spacer(minLength: nightScaled(4))
                    SVIcon(asset: "V2ChevronDown", size: nightScaled(12)).foregroundStyle(Theme.Colors.textMuted)
                }
                .font(Typography.control()).foregroundStyle(Theme.Colors.textPrimary)
                .padding(.horizontal, Theme.Spacing.sm).padding(.vertical, Theme.Spacing.xs)
                .frame(width: column)
                .background(Theme.Colors.nightControl, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .stroke(openMenu == .scope ? Theme.Colors.textSecondary : Theme.Colors.nightBorder, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false)
            .keymapMenuTrigger(.scope, focus: $focusedTrigger, cornerRadius: Theme.Radius.control) { toggleMenu(.scope, viaKeyboard: true) }
            .keymapMenuFrame(.scope)
            .accessibilityLabel(AppCopy.kmScopeLabel)
            Spacer(minLength: 0)
            Button { toggleMenu(.more, viaKeyboard: false) } label: {
                Image(systemName: "ellipsis").font(Typography.symbol(.control, .medium))
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .frame(width: nightScaled(32), height: nightScaled(32))
                    .background(openMenu == .more ? Theme.Colors.nightControl : Color.clear,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false)
            .keymapMenuTrigger(.more, focus: $focusedTrigger, cornerRadius: Theme.Radius.control) { toggleMenu(.more, viaKeyboard: true) }
            .keymapMenuFrame(.more)
            .accessibilityLabel(AppCopy.kmMore)
        }
    }

    private func appChangeCount(_ app: String) -> Int {
        map.bindings.filter { $0.app == app }.count
    }

    /// Apps with their own settings first, then the running apps.
    private var scopeChoices: [String] {
        var result = map.apps
        for app in KeymapAppNames.runningApps() where !result.contains(app) { result.append(app) }
        if let scopeApp, !result.contains(scopeApp) { result.insert(scopeApp, at: 0) }
        return result
    }

    // MARK: - File status

    @ViewBuilder
    private var fileStatus: some View {
        if let problem = snapshot.problem {
            statusBlock(head: AppCopy.kmBrokenHead, lines: [Self.describe(problem)], detail: Self.technicalDetail(problem))
        } else if !snapshot.issues.isEmpty {
            statusBlock(head: AppCopy.kmSkippedHead(snapshot.issues.count),
                        lines: snapshot.issues.prefix(4).map { AppCopy.kmRuleLine($0.index, Self.describe($0.reason)) })
        }
        if let readError = snapshot.readError {
            statusBlock(head: L10n.Notices.Keymap.readFailedHead, lines: [L10n.Notices.Keymap.readFailedBody],
                        detail: readError)
        }
        if let ioError = snapshot.ioError {
            statusBlock(head: L10n.Notices.Keymap.saveFailedHead, lines: [L10n.Notices.Common.diskBody], detail: ioError)
        }
        if let importMessage {
            statusBlock(head: importMessage.head, lines: [], detail: importMessage.detail)
        }
        let needsAccessibility = accessibilityGranted ? [] : map.triggersNeedingAccessibility(app: scopeApp)
        if !needsAccessibility.isEmpty {
            statusBlock(head: AppCopy.kmAccessibilityHead,
                        lines: [AppCopy.kmAccessibilityBody(needsAccessibility.map(Self.triggerTitle).joined(separator: AppCopy.listSeparator))],
                        actionTitle: CreatorCopy.openSystemSettings, action: openAccessibilitySettings)
        }
        if let movedNote {
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "info.circle").font(Typography.symbol(.micro))
                Text(movedNote).font(Typography.caption())
                    .frame(maxWidth: .infinity, alignment: .leading)
                SVIconButton.close(label: CreatorCopy.close) { self.movedNote = nil }
            }
            .foregroundStyle(Theme.Colors.textSecondary)
            .padding(.top, Theme.Spacing.sm).padding(.bottom, Theme.Spacing.xs)
            .transition(.opacity)
        }
    }

    /// The default button reveals the mapping file in Finder; the permission notice opens System Settings instead.
    private func statusBlock(head: String, lines: [String], detail: String? = nil,
                             actionTitle: String? = nil, action: (() -> Void)? = nil) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.md) {
            Image(systemName: "exclamationmark.triangle").font(Typography.symbol(.caption))
                .foregroundStyle(Theme.Colors.warning).padding(.top, Theme.Spacing.xxs)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(head).font(Typography.caption(.medium)).foregroundStyle(Theme.Colors.warning)
                ForEach(lines, id: \.self) { line in
                    Text(line).font(Typography.caption()).foregroundStyle(Theme.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail {
                    TechnicalDetailDisclosure(detail: detail).padding(.top, Theme.Spacing.xxs)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            linkButton(actionTitle ?? AppCopy.kmReveal, action: action ?? revealFile)
        }
        .padding(.horizontal, Theme.Spacing.md).padding(.vertical, Theme.Spacing.sm)
        .background(Theme.Colors.warning.opacity(0.07), in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        .padding(.top, Theme.Spacing.sm).padding(.bottom, Theme.Spacing.xs)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Mapping table

    private var mappingTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: gap) {
                Color.clear.frame(width: column, height: 1)
                ForEach([AppCopy.press, AppCopy.doublePress, AppCopy.hold], id: \.self) { title in
                    Text(title).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(height: nightScaled(36))
            ForEach([KeymapKey.key3, .key2, .key1], id: \.self) { key in
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: gap) {
                        keyLabel(key).frame(width: column, alignment: .leading)
                        ForEach(KeymapPress.allCases, id: \.self) { press in
                            if press == .hold && map.modifierKeys(app: scopeApp).contains(key) {
                                Text(AppCopy.kmModifier).lineLimit(1)
                                    .font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
                                    .padding(.leading, Theme.Spacing.sm)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                cell(.single(key, press))
                            }
                        }
                    }
                    .frame(height: nightScaled(58))
                    ForEach(rowNotes(key), id: \.text) { note in
                        rowNote(note)
                    }
                }
                .overlay(alignment: .top) { Rectangle().fill(Theme.Colors.divider).frame(height: 1) }
            }
            if !map.combos.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(AppCopy.kmCombosHead).font(Typography.caption(.medium)).foregroundStyle(Theme.Colors.textSecondary)
                    Text(AppCopy.kmCombosHint).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Theme.Spacing.md).padding(.bottom, Theme.Spacing.sm)
                .overlay(alignment: .top) { Rectangle().fill(Theme.Colors.divider).frame(height: 1) }
            }
            ForEach(map.combos, id: \.self) { trigger in
                if case .combo(let held, let pressed, let press) = trigger {
                    HStack(spacing: gap) {
                        HStack(spacing: Theme.Spacing.sm) {
                            SVIcon(asset: Self.iconAsset(held), size: nightScaled(16)).foregroundStyle(Theme.Colors.inkSecondaryStrong)
                            Text("+").font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
                            keyLabel(pressed)
                            if press != .tap {
                                Text(Self.pressTitle(press)).font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
                                    .lineLimit(1)
                            }
                        }
                        .frame(width: column, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Self.triggerTitle(trigger))
                        // Combos are changed in the file; only the action is shown here.
                        Text(Self.title(map.action(for: trigger, app: scopeApp)))
                            .font(Typography.control()).foregroundStyle(Theme.Colors.textPrimary).lineLimit(1)
                            .padding(.leading, Theme.Spacing.sm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(AppCopy.kmComboHint(held.rawValue)).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        HStack {
                            Spacer()
                            SVIconButton.close(label: AppCopy.kmRemoveMapping) { keymap.removeCombo(trigger) }
                                .disabled(!keymap.canEdit)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .frame(height: nightScaled(52))
                }
            }
        }
    }

    private func keyLabel(_ key: KeymapKey) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            SVIcon(asset: Self.iconAsset(key), size: nightScaled(18)).foregroundStyle(Theme.Colors.inkSecondaryStrong)
            Text(key.rawValue).font(Typography.sectionTitle()).foregroundStyle(Theme.Colors.textPrimary)
        }
    }

    private func cell(_ trigger: KeymapTrigger) -> some View {
        let label = Self.triggerTitle(trigger)
        let style: KeymapCell.Style
        let value: String
        if let scopeApp {
            if let binding = map.binding(for: trigger, app: scopeApp) {
                style = .changed
                value = Self.title(binding.action)
            } else {
                // Cells that have not been changed show the inherited action, light gray with no border.
                style = .inherited
                value = Self.title(map.globalAction(for: trigger))
            }
        } else {
            let current = map.globalAction(for: trigger)
            value = Self.title(current)
            style = current != Keymap.defaultAction(for: trigger) ? .changed : current == .none ? .empty : .regular
        }
        let id = KeymapMenuID.cell(trigger)
        return KeymapCell(value: value, style: style, isOpen: openMenu == id, accessibilityLabel: label, enabled: keymap.canEdit) {
            toggleMenu(id, viaKeyboard: false)
        }
        .keymapMenuTrigger(id, focus: $focusedTrigger, cornerRadius: Theme.Radius.control, enabled: keymap.canEdit) {
            toggleMenu(id, viaKeyboard: true)
        }
        .frame(maxWidth: .infinity)
        .keymapMenuFrame(id)
    }

    /// Recognizes only bindings that are "a single script"; multi-step actions can only be edited in the file.
    private func currentScript(_ trigger: KeymapTrigger) -> KeymapScript? {
        guard case .steps(let steps) = map.action(for: trigger, app: scopeApp),
              steps.count == 1, case .script(let script) = steps[0] else { return nil }
        return script
    }

    /// Recognizes only bindings that are "a single key"; multi-step actions can only be edited in the file.
    private func currentShortcut(_ trigger: KeymapTrigger) -> KeymapShortcut? {
        guard case .steps(let steps)? = map.binding(for: trigger, app: scopeApp)?.action,
              steps.count == 1, case .shortcut(let shortcut) = steps[0] else { return nil }
        return shortcut
    }

    // MARK: - Dropdown content

    private func menuSections(_ id: KeymapMenuID, frame: CGRect) -> [KeymapMenuSection] {
        switch id {
        case .scope: scopeSections()
        case .more: moreSections()
        case .cell(let trigger): cellSections(trigger, frame: frame)
        }
    }

    private func menuLabel(_ id: KeymapMenuID) -> String {
        switch id {
        case .scope: AppCopy.kmScopeLabel
        case .more: AppCopy.kmMore
        case .cell(let trigger): Self.triggerTitle(trigger)
        }
    }

    private func scopeSections() -> [KeymapMenuSection] {
        var sections = [KeymapMenuSection(title: nil, items: [
            KeymapMenuItem(title: AppCopy.kmAllApps, systemIcon: "square.grid.2x2", isSelected: scopeApp == nil) { scopeApp = nil },
        ])]
        let apps = scopeChoices
        if !apps.isEmpty {
            sections.append(KeymapMenuSection(title: nil, items: apps.map { app in
                KeymapMenuItem(title: KeymapAppNames.name(for: app), appIcon: app,
                               detail: appChangeCount(app) > 0 ? "\(appChangeCount(app))" : "",
                               isSelected: scopeApp == app) { scopeApp = app }
            }))
        }
        sections.append(KeymapMenuSection(title: nil, items: [
            KeymapMenuItem(title: AppCopy.kmChooseApp, systemIcon: "plus") {
                if let app = KeymapAppNames.chooseApp() { scopeApp = app }
            },
        ]))
        return sections
    }

    private func moreSections() -> [KeymapMenuSection] {
        let reset: KeymapMenuItem
        if let scopeApp {
            reset = KeymapMenuItem(title: AppCopy.kmRemoveApp(KeymapAppNames.name(for: scopeApp)),
                                   isEnabled: keymap.canEdit && appChangeCount(scopeApp) > 0) { keymap.removeApp(scopeApp) }
        } else {
            reset = KeymapMenuItem(title: AppCopy.restoreDefaultSettings,
                                   isEnabled: snapshot.problem != nil || !snapshot.document.entries.isEmpty) { keymap.restoreDefaults() }
        }
        return [
            KeymapMenuSection(title: nil, items: [reset]),
        ]
    }

    /// Cell dropdown: shortcut at the top (settable in every scope); actions list only device-specific ones (voice, confirm, cancel, undo);
    /// then script and "None". Switch window and open SlashVibe can still be written in the file and the UI does not list them.
    private func cellSections(_ trigger: KeymapTrigger, frame: CGRect) -> [KeymapMenuSection] {
        let device: [KeymapBuiltin] = [.sayToggle, .sayHold, .confirm, .cancel, .undo]
        let current = map.action(for: trigger, app: scopeApp)
        let inherits = scopeApp != nil && map.binding(for: trigger, app: scopeApp) == nil
        // Device functions write the key they sit on at the right: before choosing, you can see who will be replaced.
        func item(_ builtin: KeymapBuiltin, showsWhere: Bool) -> KeymapMenuItem {
            let allowed = builtin.isAllowed(on: trigger)
            return KeymapMenuItem(title: Self.title(.builtin(builtin)),
                                  detail: !allowed ? AppCopy.kmHoldOnly : showsWhere ? whereIs(.builtin(builtin)) : "",
                                  isSelected: !inherits && current == .builtin(builtin), isEnabled: allowed) {
                assign(.builtin(builtin), to: trigger)
            }
        }
        let shortcut = currentShortcut(trigger)
        var sections: [KeymapMenuSection] = []
        if scopeApp != nil {
            sections.append(KeymapMenuSection(title: nil, items: [
                KeymapMenuItem(title: AppCopy.kmSameAsAllApps, detail: Self.title(map.globalAction(for: trigger)),
                               isSelected: inherits) { restore(trigger) },
            ]))
        } else if case .builtin(let original) = Keymap.defaultAction(for: trigger), original != .none, current != .builtin(original) {
            sections.append(KeymapMenuSection(title: nil, items: [
                KeymapMenuItem(title: AppCopy.kmRestoreCell(Self.title(.builtin(original))), systemIcon: "arrow.uturn.backward") {
                    restore(trigger)
                },
            ]))
        }
        sections.append(KeymapMenuSection(title: nil, items: [
            KeymapMenuItem(title: AppCopy.kmMapKey, systemIcon: "keyboard", detail: shortcut?.label ?? "",
                           isSelected: !inherits && shortcut != nil) { recordShortcut(trigger, below: frame) },
        ]))
        // This cell holds the only key of some core action: before choosing something else, explain where it will be moved.
        let moveNotice: String? = map.displacedCore(by: .none, at: trigger, app: scopeApp).map { displaced in
            let name = Self.title(.builtin(displaced))
            return map.relocationSlot(for: displaced, from: trigger, app: scopeApp)
                .map { AppCopy.kmMoveNotice(name, Self.triggerTitle($0)) } ?? AppCopy.kmMoveNoSlot(name)
        }
        sections.append(KeymapMenuSection(title: moveNotice ?? AppCopy.kmDeviceActions, items: device.map { item($0, showsWhere: true) }))
        // Scripts can be set both globally and per app: scripts in the local file run directly.
        sections.append(KeymapMenuSection(title: nil, items: [
            KeymapMenuItem(title: AppCopy.kmScriptItem, detail: "", isSelected: !inherits && currentScript(trigger) != nil) {
                editScript(KeymapScriptEdit(trigger: trigger, app: scopeApp, initial: currentScript(trigger)))
            },
            item(.none, showsWhere: false),
        ]))
        return sections
    }

    /// Place an action; if the replaced core action has no other key, move it to an empty slot and explain.
    private func assign(_ action: KeymapAction, to trigger: KeymapTrigger) {
        let displaced = map.displacedCore(by: action, at: trigger, app: scopeApp)
        let slot = keymap.place(action, at: trigger, app: scopeApp)
        movedNote = displaced.map { core in
            let name = Self.title(.builtin(core))
            return slot.map { AppCopy.kmMoved(name, Self.triggerTitle($0)) } ?? AppCopy.kmNoKey(name)
        }
    }

    private func restore(_ trigger: KeymapTrigger) {
        keymap.restore(trigger, app: scopeApp)
        movedNote = nil
    }

    /// Where this action currently is (the result in effect under the current scope).
    private func whereIs(_ action: KeymapAction) -> String {
        map.triggers.filter { map.action(for: $0, app: scopeApp) == action }
            .map(Self.triggerTitle).joined(separator: AppCopy.listSeparator)
    }

    // MARK: - Prompts when something goes wrong

    private struct RowNote: Hashable {
        let text: String
        let isWarning: Bool
    }

    /// Only remind about a double-click the user set themselves (the default KEY3 double-click undo is not reminded); a reminder for a core action with no key hangs on the row where it used to sit.
    private func rowNotes(_ key: KeymapKey) -> [RowNote] {
        var notes: [RowNote] = []
        if snapshot.problem == nil {
            for core in map.missingCoreActions where Self.defaultKey(of: core) == key {
                notes.append(RowNote(text: AppCopy.kmNoKey(Self.coreTitle(core)), isWarning: true))
            }
        }
        let tap = map.action(for: .single(key, .tap), app: scopeApp)
        let double = map.action(for: .single(key, .double), app: scopeApp)
        if double != .none, double != Keymap.defaultAction(for: .single(key, .double)), tap != .none {
            notes.append(RowNote(text: tap == .builtin(.sayToggle) ? AppCopy.kmDelayTalk : AppCopy.kmDelay, isWarning: false))
        }
        // KEY3's single click already takes effect on release; it changes only after KEY2 is used as a modifier, which needs explaining.
        if key == .key2, tap != .none, map.modifierKeys(app: scopeApp).contains(.key2) {
            notes.append(RowNote(text: AppCopy.kmTapOnRelease(key.rawValue), isWarning: false))
        }
        return notes
    }

    private func rowNote(_ note: RowNote) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.sm) {
            Image(systemName: note.isWarning ? "exclamationmark.triangle" : "info.circle").font(Typography.symbol(.micro))
                .padding(.top, Theme.Spacing.xxs)
            Text(note.text).font(Typography.caption())
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(note.isWarning ? Theme.Colors.warning : Theme.Colors.textSecondary)
        .padding(.leading, column + gap).padding(.bottom, Theme.Spacing.sm).padding(.top, nightScaled(-4))
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    /// The key where a core action sits by default: when there is no key the reminder hangs below this row.
    private static func defaultKey(of core: KeymapBuiltin.Core) -> KeymapKey {
        switch core {
        case .say: .key1
        case .confirm: .key2
        case .cancel, .undo: .key3
        }
    }

    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).underline().font(Typography.caption()).foregroundStyle(Theme.Colors.textSecondary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Import, export, show in Finder

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let document = KeymapFileCodec.decode(data)
            if let problem = document.problem {
                importMessage = ImportMessage(head: AppCopy.kmImportFailed(Self.describe(problem)),
                                              detail: Self.technicalDetail(problem))
                return
            }
            importMessage = nil
            reviewImport(KeymapImportReview(data: data, document: document))
        } catch {
            importMessage = ImportMessage(head: AppCopy.kmImportFailed(L10n.Notices.Keymap.cannotReadChosenFile),
                                          detail: String(describing: error))
        }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "keymap.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try keymap.exportData().write(to: url, options: .atomic)
        } catch {
            importMessage = ImportMessage(head: L10n.Notices.Keymap.saveFailedHead, detail: String(describing: error))
        }
    }

    private func revealFile() {
        let url = keymap.fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let folder = url.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                let nsError = error as NSError
                SlashVibeLog.log("keymap reveal: cannot create keymap folder (\(nsError.domain) \(nsError.code))",
                                 category: .ui, level: .error)
                importMessage = ImportMessage(head: L10n.Notices.Keymap.saveFailedHead, detail: String(describing: error))
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        }
    }

    // MARK: - Mapping file

    private var fileSummary: String {
        let document = snapshot.document
        guard document.problem == nil, !document.entries.isEmpty else { return AppCopy.kmFileDefault }
        let counts = Self.counts(document)
        return AppCopy.kmFileSummary(counts.singles, counts.combos, counts.scripts)
    }

    static func counts(_ document: KeymapDocument) -> (singles: Int, combos: Int, scripts: Int) {
        let bindings = document.keymap.bindings
        return (bindings.filter { !$0.trigger.isCombo }.count, bindings.filter(\.trigger.isCombo).count, document.scripts.count)
    }

    private var fileCard: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(AppCopy.kmFileHead).font(Typography.sectionTitle()).foregroundStyle(Theme.Colors.textPrimary)
                Text(fileSummary).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.Spacing.sm) {
                SVPageButton(title: AppCopy.kmImport, disabled: !keymap.canEdit, action: importFile)
                SVPageButton(title: AppCopy.kmExport, disabled: snapshot.problem != nil, action: exportFile)
                SVPageButton(title: AppCopy.kmReveal, action: revealFile)
                Spacer(minLength: 0)
                SVPageButton(title: AppCopy.kmCopyForAgent, action: copyForAgent)
            }
            if copiedNote {
                Text(AppCopy.kmCopied).font(Typography.caption()).foregroundStyle(Theme.Colors.textSecondary)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, Theme.Spacing.xxl).padding(.vertical, Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Colors.cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).stroke(Theme.Colors.cardBorder, lineWidth: 1))
    }

    /// File path and format description, to be pasted to the user's own Agent to write keymap.json.
    private func copyForAgent() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(AppCopy.kmAgentGuide(keymap.fileURL.path), forType: .string)
        copiedNote = true
    }

    // MARK: - Copy

    static func title(_ action: KeymapAction) -> String {
        switch action {
        case .builtin(let builtin):
            switch builtin {
            case .sayToggle: AppCopy.kmTalkToggle
            case .sayHold: AppCopy.kmTalkHold
            case .confirm: AppCopy.kmConfirm
            case .cancel: AppCopy.kmCancel
            case .undo: AppCopy.kmUndo
            case .windowNext: AppCopy.kmNextWindow
            case .windowPrevious: AppCopy.kmPrevWindow
            case .openSlashVibe: AppCopy.openSlashVibe
            case .none: AppCopy.kmNone
            }
        case .steps(let steps):
            if steps.count == 1, case .shortcut(let shortcut) = steps[0] {
                shortcut.label
            } else if steps.count == 1, case .script(let script) = steps[0] {
                AppCopy.kmScriptValue(Self.scriptLanguageTitle(script.language))
            } else {
                AppCopy.kmStepsValue(steps.count)
            }
        }
    }

    static func scriptLanguageTitle(_ language: KeymapScript.Language) -> String {
        switch language {
        case .applescript: "AppleScript"
        case .javascript: "JavaScript"
        case .shell: "Shell"
        }
    }

    static func triggerTitle(_ trigger: KeymapTrigger) -> String {
        switch trigger {
        case .single(let key, let press):
            return "\(key.rawValue) \(pressTitle(press))"
        case .combo(let held, let pressed, let press):
            let second = press == .tap ? pressed.rawValue : "\(pressTitle(press)) \(pressed.rawValue)"
            return AppCopy.kmComboTitle(held.rawValue, second)
        }
    }

    static func pressTitle(_ press: KeymapPress) -> String {
        switch press {
        case .tap: AppCopy.press
        case .double: AppCopy.doublePress
        case .hold: AppCopy.hold
        }
    }

    static func iconAsset(_ key: KeymapKey) -> String {
        switch key {
        case .key1: "OnboardingHardwareDictate"
        case .key2: "OnboardingHardwareSend"
        case .key3: "OnboardingHardwareCancel"
        }
    }

    static func coreTitle(_ core: KeymapBuiltin.Core) -> String {
        switch core {
        case .say: AppCopy.kmSay
        case .confirm: AppCopy.kmConfirm
        case .cancel: AppCopy.kmCancel
        case .undo: AppCopy.kmUndo
        }
    }

    /// The parser's raw text goes only to developers; users see only "near line N".
    private static func malformedLine(_ detail: String) -> String {
        if let match = detail.range(of: #"line (\d+)"#, options: .regularExpression),
           let number = Int(detail[match].dropFirst(5)) {
            return L10n.Notices.Keymap.malformedAtLine(number)
        }
        return L10n.Notices.Keymap.malformed
    }

    static func technicalDetail(_ problem: KeymapFileProblem) -> String? {
        if case .malformedJSON(let detail) = problem { return detail }
        return nil
    }

    static func describe(_ problem: KeymapFileProblem) -> String {
        switch problem {
        case .malformedJSON(let detail): Self.malformedLine(detail)
        case .notAKeymap: AppCopy.kmBrokenShape
        case .unsupportedVersion(let version): AppCopy.kmBrokenVersion(version)
        }
    }

    static func describe(_ reason: KeymapIssue.Reason) -> String {
        switch reason {
        case .notAnObject: AppCopy.kmIssueNotObject
        case .missingKey: AppCopy.kmIssueMissingKey
        case .firmwareKey(let key): AppCopy.kmIssueFirmwareKey(key)
        case .unknownKey(let key): AppCopy.kmIssueUnknownKey(key)
        case .unknownPress(let press): AppCopy.kmIssueUnknownPress(press)
        case .comboModifierNotAllowed(let key): AppCopy.kmIssueComboModifier(key)
        case .comboSameKey: AppCopy.kmIssueComboSameKey
        case .missingAction: AppCopy.kmIssueMissingAction
        case .unknownAction(let action): AppCopy.kmIssueUnknownAction(action)
        case .holdOnlyAction: AppCopy.kmIssueHoldOnly
        case .unknownStep(let step): AppCopy.kmIssueUnknownStep(step)
        case .invalidShortcut(let text): AppCopy.kmIssueShortcut(text)
        case .invalidURL(let text): AppCopy.kmIssueURL(text)
        case .invalidWait: AppCopy.kmIssueWait
        case .emptyValue(let name): AppCopy.kmIssueEmpty(name)
        case .scriptTooLong: AppCopy.kmIssueScriptTooLong
        case .invalidApp: AppCopy.kmIssueApp
        case .overridden(let index): AppCopy.kmIssueOverridden(index)
        }
    }
}

private struct KeymapColumnWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 160
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
