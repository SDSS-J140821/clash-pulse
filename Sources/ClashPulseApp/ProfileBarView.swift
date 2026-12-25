import ClashPulseCore
import SwiftUI

struct ProfileBarView: View {
    @Bindable var viewModel: ClashPulseViewModel
    @State private var draftName: String = ""
    @State private var draftURL: String = ""

    var body: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    pillButton(
                        title: "综合",
                        isSelected: viewModel.viewMode == .overall,
                        showsBoundIcon: false
                    ) {
                        viewModel.selectViewMode(.overall)
                    }

                    ForEach(viewModel.enabledProfiles) { profile in
                        pillButton(
                            title: profile.name,
                            isSelected: viewModel.viewMode == .profile(profile.id),
                            showsBoundIcon: profile.boundGroupName?.isEmpty == false
                        ) {
                            viewModel.selectViewMode(.profile(profile.id))
                        }
                    }

                    Button {
                        viewModel.showingQuickAddProfile.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: viewModel.showingQuickAddProfile ? "xmark" : "plus")
                                .font(.system(size: 9, weight: .bold))
                            Text("新增")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .foregroundStyle(viewModel.showingQuickAddProfile ? Color.primary : Color.secondary)
                        .background(.quaternary.opacity(0.55), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 1)
            }

            if viewModel.showingQuickAddProfile {
                quickAddDrawer
            }
        }
    }

    private func pillButton(
        title: String,
        isSelected: Bool,
        showsBoundIcon: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if showsBoundIcon {
                    Image(systemName: "link")
                        .font(.system(size: 8.5))
                        .opacity(0.85)
                }
                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .background(
                isSelected
                    ? AnyShapeStyle(Color.accentColor)
                    : AnyShapeStyle(.quaternary.opacity(0.65)),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private var quickAddDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("场景名称，如 Skydive", text: $draftName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            TextField("探测 URL，如 https://skydive.example.com", text: $draftURL)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .onSubmit {
                    submitQuickAdd()
                }

            HStack {
                Spacer()
                Button("取消") {
                    draftName = ""
                    draftURL = ""
                    viewModel.showingQuickAddProfile = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("添加并启用") {
                    submitQuickAdd()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(
                    draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || draftURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(8)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private func submitQuickAdd() {
        if viewModel.addCustomProfile(name: draftName, url: draftURL) {
            draftName = ""
            draftURL = ""
        }
    }
}
