import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var i18n = LocalizationStore.shared

    @State private var showingAddHost = false
    @State private var showingAccountSheet = false

    var body: some View {
        NavigationSplitView {
            HostListView(
                showingAddHost: $showingAddHost,
                showingAccountSheet: $showingAccountSheet
            )
        } detail: {
            if let host = store.selectedHost {
                HostDetailView(host: host)
            } else {
                emptyDetailView
            }
        }
        .tint(AppTheme.accent)
        .sheet(isPresented: $showingAddHost) {
            HostEditorSheet(existingHost: nil)
        }
        .sheet(isPresented: $showingAccountSheet) {
            AccountSheet()
        }
        .fullScreenCover(item: $store.activeStream) { target in
            StreamView(target: target) {
                store.activeStream = nil
            }
            .environmentObject(store)
        }
    }

    private var emptyDetailView: some View {
        VStack(spacing: 16) {
            Image(systemName: "ipad.and.iphone")
                .font(.system(size: 48))
                .foregroundStyle(AppTheme.accent)
            Text("NodeDeck for iPadOS")
                .font(.title2.weight(.bold))
            Text(L("Select a host from the sidebar, sign in to sync your NodeDeck devices, or add a Sunshine host directly by IP.", "从左侧边栏选择一台主机，登录控制面账号自动同步设备，或手动添加局域网内的 Sunshine 主机。"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)

            HStack(spacing: 12) {
                Button {
                    showingAddHost = true
                } label: {
                    Label(L("Add Host", "添加主机"), systemImage: "plus")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accent)

                Button {
                    showingAccountSheet = true
                } label: {
                    Label(L("Sign In", "登录账号"), systemImage: "person.crop.circle")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.groupedBackground)
    }
}
