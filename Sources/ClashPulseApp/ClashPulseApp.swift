import AppKit
import ClashPulseCore
import SwiftUI

@main
struct ClashPulseApp: App {
    @State private var viewModel: ClashPulseViewModel

    init() {
        let vm = ClashPulseViewModel()
        _viewModel = State(initialValue: vm)
        Task { @MainActor in
            await vm.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            PopoverRootView(viewModel: viewModel)
        } label: {
            MenuBarLabelView(viewModel: viewModel)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @Environment(\.colorScheme) private var colorScheme
    let viewModel: ClashPulseViewModel

    var body: some View {
        let appearanceName: NSAppearance.Name = (colorScheme == .dark) ? .darkAqua : .aqua
        Image(
            nsImage: MenuBarIconFactory.icon(
                healthLevel: viewModel.menuBarHealthLevel,
                isDisconnected: viewModel.isMenuBarDisconnected,
                appearanceName: appearanceName
            )
        )
        .renderingMode(.original)
        .accessibilityLabel("ClashPulse")
        .help(viewModel.menuBarTitle)
    }
}
